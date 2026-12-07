#include "dm_api.h"

#include <climits>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <new>
#include <string>
#include <unordered_map>
#include <vector>

#include "bin/dartutils.h"
#include "bin/file.h"
#include "bin/file_system_watcher.h"
#include "bin/io_service.h"
#include "bin/platform.h"
#include "bin/process.h"
#include "bin/security_context.h"
#include "bin/socket.h"
#include "bin/vmservice_impl.h"
#include "include/bin/dart_io_api.h"
#include "include/bin/native_assets_api.h"
#include "include/dart_embedder_api.h"
#include "process_initialization.h"

#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif

#ifndef DM_PUBLIC_HEADERS_ID
#error DM_PUBLIC_HEADERS_ID must identify the delivered public headers
#endif
#ifndef DM_DART_REVISION
#error DM_DART_REVISION must identify the locked Dart sources
#endif
#ifndef DM_TARGET_ABI
#error DM_TARGET_ABI must identify the runtime target
#endif

namespace {

enum class EmbedderPhase { fresh, failed, ready, blocked, closed };
enum class IsolatePhase { fresh, core_ready, ready, failed, shutdown };

std::mutex embedder_lock;
EmbedderPhase embedder_phase = EmbedderPhase::fresh;
bool io_alive = false;
size_t live_groups = 0;
bool hooks_installed = false;
DM_ExitHook exit_hook = nullptr;
void* exit_hook_data = nullptr;
std::string executable, resolved_executable, root_certs_file, root_certs_cache,
    temporary_directory;
std::vector<std::string> executable_arguments;
std::vector<char*> executable_argv;
std::string embedder_name = "dm";
std::mutex groups_lock;
std::mutex service_lock;
std::string service_uri;
#ifndef PRODUCT
bool service_reserved = false;
#endif

char* Error(const char* text) {
  char* error = strdup(text ? text : "Unknown Dart embedder error");
  // NULL is success in the Dart native API convention, never an OOM error.
  if (!error) {
    std::abort();
  }
  return error;
}

template <typename T>
bool Valid(const T* value) {
  return value && value->struct_size >= sizeof(T) &&
         value->api_major == DM_API_VERSION_MAJOR;
}

bool AbsolutePath(const char* path) {
  return path && path[0] == '/';
}

bool AbsoluteURI(const char* uri) {
  if (!uri || !((*uri >= 'A' && *uri <= 'Z') || (*uri >= 'a' && *uri <= 'z'))) {
    return false;
  }
  for (const char* p = uri + 1; *p; ++p) {
    if (*p == ':') {
      return true;
    }
    if (!((*p >= 'A' && *p <= 'Z') || (*p >= 'a' && *p <= 'z') ||
          (*p >= '0' && *p <= '9') || *p == '+' || *p == '-' || *p == '.')) {
      return false;
    }
  }
  return false;
}

bool ServiceName(const std::string& name) {
  return name == DART_VM_SERVICE_ISOLATE_NAME ||
         name == DART_KERNEL_ISOLATE_NAME;
}

bool IOReady() {
  std::lock_guard<std::mutex> guard(embedder_lock);
  return embedder_phase == EmbedderPhase::ready && io_alive;
}

void OnExit(int64_t code) {
  // Registration is immutable while VM threads can invoke this callback.
  if (exit_hook) {
    exit_hook(code, exit_hook_data);
  }
}

}  // namespace

struct DM_IsolateGroupContext {
  std::mutex lock;
  size_t references = 0;
  bool assets_ready = false;
  Dart_IsolateGroupId group_id = 0;
  std::string script = "data:application/vnd.dm,embedded";
  std::string packages, asset_base;
};

struct DM_IsolateContext {
  DM_IsolateGroupContext* group;
  DM_IsolateRole role = DM_ISOLATE_APPLICATION;
  uint64_t flags = 0;
  std::string namespace_root;
  Dart_Isolate isolate = nullptr;
  IsolatePhase phase = IsolatePhase::fresh;
  bool main_started = false;
  Dart_PersistentHandle isolate_library = nullptr;
  Dart_PersistentHandle drain_name = nullptr;
};

struct DM_NativeLibrary {
  void* handle;
  DM_NativeLibraryKind kind;
};

namespace {

std::unordered_map<Dart_IsolateGroupId, DM_IsolateGroupContext*> groups;

void* OpenRelativeAsset(const char* path, char** error) {
  // No reinterpretation of host-owned isolate/group callback data.
  std::string base;
  {
    std::lock_guard<std::mutex> guard(groups_lock);
    auto found = groups.find(Dart_CurrentIsolateGroupId());
    if (found == groups.end()) {
      *error = Error("No DM native assets context for this isolate group");
      return nullptr;
    }
    base = found->second->asset_base;
  }
  return dart::bin::NativeAssets::DlopenRelative(
      path, base.empty() ? nullptr : base.c_str(), error);
}

Dart_Handle CheckIsolate(DM_IsolateContext* context, IsolatePhase phase) {
  if (!context || !IOReady()) {
    return Dart_NewApiError("DM isolate context or embedder is not ready");
  }
  if (context->phase != phase) {
    return Dart_NewApiError("Invalid DM isolate initialization stage");
  }
  {
    std::lock_guard<std::mutex> guard(context->group->lock);
    if (!context->group->assets_ready ||
        context->group->group_id != Dart_CurrentIsolateGroupId()) {
      return Dart_NewApiError(
          "Initialize native assets for the matching group first");
    }
  }
  if (context->isolate && context->isolate != Dart_CurrentIsolate()) {
    return Dart_NewApiError("DM isolate context belongs to another isolate");
  }
  return Dart_Null();
}

void ReleaseHandles(DM_IsolateContext* context) {
  if (context->isolate_library) {
    Dart_DeletePersistentHandle(context->isolate_library);
    context->isolate_library = nullptr;
  }
  if (context->drain_name) {
    Dart_DeletePersistentHandle(context->drain_name);
    context->drain_name = nullptr;
  }
}

#ifndef PRODUCT
void NotifyService(Dart_NativeArguments args) {
  const char* uri = nullptr;
  Dart_EnterScope();
  auto result = Dart_StringToCString(Dart_GetNativeArgument(args, 0), &uri);
  if (!Dart_IsError(result)) {
    std::lock_guard<std::mutex> guard(service_lock);
    service_uri = uri;
  }
  Dart_ExitScope();
}

void ShutdownService(Dart_NativeArguments) {
  std::lock_guard<std::mutex> guard(service_lock);
  service_uri.clear();
}

Dart_NativeFunction ServiceResolver(Dart_Handle name, int count,
                                    bool* auto_scope) {
  *auto_scope = true;
  const char* text = nullptr;
  if (Dart_IsError(Dart_StringToCString(name, &text))) {
    return nullptr;
  }
  if (count == 1 && !std::strcmp(text, "VMServiceIO_NotifyServerState")) {
    return NotifyService;
  }
  if (count == 0 && !std::strcmp(text, "VMServiceIO_Shutdown")) {
    return ShutdownService;
  }
  return nullptr;
}
#endif

}  // namespace

extern "C" {

DM_ApiVersion DM_GetApiVersion(void) {
  return {DM_API_VERSION_MAJOR, DM_API_VERSION_MINOR};
}

bool DM_HasCapability(uint64_t capabilities) {
  uint64_t available = DM_CAPABILITY_NATIVE_ASSETS;
#ifdef DART_PRECOMPILED_RUNTIME
  available |= DM_CAPABILITY_AOT;
#ifndef PRODUCT
  available |= DM_CAPABILITY_VM_SERVICE_AOT;
#endif
#endif
#if defined(__linux__)
  available |= DM_CAPABILITY_FILESYSTEM_NAMESPACE;
#endif
#ifndef PRODUCT
  available |=
      DM_CAPABILITY_NETWORK_PROFILING | DM_CAPABILITY_MICROTASK_PROFILING;
#endif
  // Kernel service/JIT helpers are not implemented by this AOT archive.
  return capabilities != 0 && (capabilities & ~available) == 0;
}

char* DM_GetBuildInfo(DM_BuildInfo* out_info) {
  if (!Valid(out_info)) {
    return Error("Invalid DM_BuildInfo size or API major");
  }
  DM_BuildInfo info{};
  info.struct_size = out_info->struct_size;
  info.api_major = DM_API_VERSION_MAJOR;
  info.dart_version = Dart_VersionString();
  info.dart_revision = DM_DART_REVISION;
  info.runtime_build_id = DM_RUNTIME_BUILD_ID;
  info.public_headers_id = DM_PUBLIC_HEADERS_ID;
  info.target_abi = DM_TARGET_ABI;
#ifdef PRODUCT
  info.build_mode = "release";
#else
  info.build_mode = "profile";
#endif
  for (uint64_t bit = 1; bit <= DM_CAPABILITY_MICROTASK_PROFILING; bit <<= 1) {
    if (DM_HasCapability(bit)) {
      info.capabilities |= bit;
    }
  }
  *out_info = info;
  return nullptr;
}

char* DM_InitializeEmbedder(const DM_EmbedderOptions* options) {
  DM_EmbedderOptions defaults{};
  defaults.struct_size = sizeof(defaults);
  defaults.api_major = DM_API_VERSION_MAJOR;
  const auto* o = options ? options : &defaults;
  // Validate before claiming process-global state, so bad parameters are
  // fixable.
  if (!Valid(o) || o->icu_mode > DM_ICU_HOST_INITIALIZED ||
      o->signal_policy > DM_SIGNALS_HOST_MANAGED ||
      (o->flags & ~UINT64_C(63)) ||
      o->executable_argument_count > INT_MAX - 1 ||
      (o->executable_argument_count && !o->executable_arguments)) {
    return Error(
        "Invalid DM_EmbedderOptions size, version, flags or arguments");
  }
  for (size_t i = 0; i < o->executable_argument_count; ++i) {
    if (!o->executable_arguments[i]) {
      return Error("NULL executable argument");
    }
  }
  for (const char* path : {o->root_certs_file, o->root_certs_cache,
                           o->system_temp_directory, o->resolved_executable}) {
    if (path && !AbsolutePath(path)) {
      return Error("Embedder path must be absolute");
    }
  }
#if !defined(__ANDROID__)
  if (o->system_temp_directory) {
    return Error(
        "System temporary directory override is supported only on Android");
  }
#endif
  std::lock_guard<std::mutex> guard(embedder_lock);
  if (embedder_phase != EmbedderPhase::fresh) {
    return Error("DM embedder initialization has already been attempted");
  }
  embedder_phase = EmbedderPhase::failed;
  std::string failure;
  if ((o->signal_policy == DM_SIGNALS_EMBEDDED &&
       !dm::dart_adapter::InitializeProcessSignals(&failure)) ||
      (o->icu_mode == DM_ICU_BUNDLED &&
       !dm::dart_adapter::InitializeICU(&failure))) {
    return Error(failure.c_str());
  }
  executable = o->executable ? o->executable : "";
  resolved_executable = o->resolved_executable ? o->resolved_executable : "";
  if (resolved_executable.empty()) {
    char path[PATH_MAX + 1];
    auto length =
        dart::bin::Platform::ResolveExecutablePathInto(path, sizeof(path));
    if (length < 0 || static_cast<size_t>(length) >= sizeof(path)) {
      return Error(
          "Unable to resolve executable path before VM initialization");
    }
    resolved_executable.assign(path, length);
  }
  if (executable.empty()) {
    executable = resolved_executable;
  }
  dart::bin::Platform::SetExecutableName(executable.c_str());
  dart::bin::Platform::SetResolvedExecutableName(resolved_executable.c_str());
  for (size_t i = 0; i < o->executable_argument_count; ++i) {
    executable_arguments.emplace_back(o->executable_arguments[i]);
  }
  executable_argv.push_back(nullptr);
  for (auto& argument : executable_arguments) {
    executable_argv.push_back(argument.data());
  }
  dart::bin::Platform::SetExecutableArguments(executable_argv.size(),
                                              executable_argv.data());
  root_certs_file = o->root_certs_file ? o->root_certs_file : "";
  root_certs_cache = o->root_certs_cache ? o->root_certs_cache : "";
  dart::bin::SSLCertContext::set_root_certs_file(
      root_certs_file.empty() ? nullptr : root_certs_file.c_str());
  dart::bin::SSLCertContext::set_root_certs_cache(
      root_certs_cache.empty() ? nullptr : root_certs_cache.c_str());
  dart::bin::SSLCertContext::set_long_ssl_cert_evaluation(
      o->flags & DM_EMBEDDER_LONG_SSL_EVALUATION);
  dart::bin::SSLCertContext::set_bypass_trusting_system_roots(
      o->flags & DM_EMBEDDER_BYPASS_SYSTEM_ROOTS);
  dart::bin::Socket::set_short_socket_read(o->flags &
                                           DM_EMBEDDER_SHORT_SOCKET_READ);
  dart::bin::Socket::set_short_socket_write(o->flags &
                                            DM_EMBEDDER_SHORT_SOCKET_WRITE);
  dart::bin::FileSystemWatcher::set_delayed_filewatch_callback(
      o->flags & DM_EMBEDDER_DELAYED_FILEWATCH);
  if (o->max_io_concurrency) {
    dart::bin::IOService::set_max_concurrency(o->max_io_concurrency);
  }
  if (o->flags & DM_EMBEDDER_SUPPRESS_CORE_DUMP) {
    dart::bin::Platform::SetCoreDumpResourceLimit(0);
  }
#if defined(__ANDROID__)
  temporary_directory =
      o->system_temp_directory ? o->system_temp_directory : "";
  if (o->system_temp_directory) {
    dart::bin::SetSystemTempDirectory(temporary_directory.c_str());
  }
#endif
  char* error = nullptr;
  if (!dart::embedder::InitOnce(&error)) {
    return error ? error : Error("Dart IO initialization failed");
  }
  io_alive = true;
  embedder_phase = EmbedderPhase::ready;
  return nullptr;
}

char* DM_SetExitHook(DM_ExitHook hook, void* user_data) {
  // The host registers before Dart_Initialize and serializes lifecycle calls.
  std::lock_guard<std::mutex> guard(embedder_lock);
  if (embedder_phase != EmbedderPhase::ready) {
    return Error("DM embedder is not ready");
  }
  exit_hook = hook;
  exit_hook_data = user_data;
  dart::bin::Process::SetExitHook(hook ? OnExit : nullptr);
  return nullptr;
}

char* DM_ApplyVMDefaults(Dart_InitializeParams* params) {
  if (!params || (params->version != 0 &&
                  params->version != DART_INITIALIZE_PARAMS_CURRENT_VERSION)) {
    return Error("Invalid Dart_InitializeParams version");
  }
  const int supplied =
      (params->file_open != nullptr) + (params->file_read != nullptr) +
      (params->file_write != nullptr) + (params->file_close != nullptr);
  if (supplied != 0 && supplied != 4) {
    return Error("Provide all four Dart file callbacks or none");
  }
  params->version = DART_INITIALIZE_PARAMS_CURRENT_VERSION;
  if (!supplied) {
    params->file_open = DM_OpenFile;
    params->file_read = DM_ReadFile;
    params->file_write = DM_WriteFile;
    params->file_close = DM_CloseFile;
  }
  if (!params->entropy_source) {
    params->entropy_source = DM_GetEntropy;
  }
  return nullptr;
}

char* DM_InitializeVMHooks(const DM_VMHookOptions* options) {
  if (!Valid(options) || (options->hooks & ~UINT64_C(3))) {
    return Error("Invalid DM_VMHookOptions");
  }
  // Dart_Initialize has already returned; never call this while it is creating
  // the service isolate. Registering public callbacks may itself enter the VM.
  std::lock_guard<std::mutex> guard(embedder_lock);
  if (embedder_phase != EmbedderPhase::ready || hooks_installed) {
    return Error("VM hooks require a ready embedder and single registration");
  }
#ifdef PRODUCT
  if (options->hooks) {
    return Error("VM diagnostic hooks are unavailable in this Product build");
  }
#else
  if (options->hooks & DM_VM_HOOK_SERVICE_STREAMS) {
    char* error = Dart_SetServiceStreamCallbacks(DM_ServiceStreamListen,
                                                 DM_ServiceStreamCancel);
    if (error) {
      return error;
    }
  }
  if (options->hooks & DM_VM_HOOK_EMBEDDER_INFORMATION) {
    embedder_name = options->embedder_name ? options->embedder_name : "dm";
    Dart_SetEmbedderInformationCallback(DM_GetIOEmbedderInformation);
  }
#endif
  hooks_installed = true;
  return nullptr;
}

char* DM_CleanupEmbedder(DM_VMDisposition disposition) {
  if (disposition > DM_VM_CLEANUP_FAILED) {
    return Error("Invalid DM VM disposition");
  }
  std::lock_guard<std::mutex> guard(embedder_lock);
  if (embedder_phase == EmbedderPhase::blocked) {
    return Error("VM cleanup failed; IO must remain alive");
  }
  if (disposition == DM_VM_CLEANUP_FAILED) {
    embedder_phase = EmbedderPhase::blocked;
    return Error("VM cleanup failed; IO must remain alive");
  }
  if (live_groups) {
    return Error(
        "Release all DM isolate/group contexts before embedder cleanup");
  }
  if (embedder_phase == EmbedderPhase::closed) {
    return nullptr;
  }
  if (io_alive) {
    dart::bin::Process::SetExitHook(nullptr);
    dart::embedder::Cleanup();
    io_alive = false;
  }
  exit_hook = nullptr;
  exit_hook_data = nullptr;
  {
    std::lock_guard<std::mutex> service(service_lock);
    service_uri.clear();
  }
  embedder_phase = EmbedderPhase::closed;
  return nullptr;
}

void* DM_OpenFile(const char* name, bool write) {
  return dart::bin::OpenFile(name, write);
}

void DM_ReadFile(uint8_t** data, intptr_t* length, void* stream) {
  dart::bin::ReadFile(data, length, stream);
}

void DM_WriteFile(const void* data, intptr_t length, void* stream) {
  dart::bin::WriteFile(data, length, stream);
}

void DM_CloseFile(void* stream) {
  dart::bin::CloseFile(stream);
}

bool DM_GetEntropy(uint8_t* buffer, intptr_t length) {
  if (length < 0 || (length && !buffer)) {
    return false;
  }
  return length == 0 || dart::bin::DartUtils::EntropySource(buffer, length);
}

char* DM_CreateIsolateGroupContext(const DM_IsolateGroupOptions* options,
                                   DM_IsolateGroupContext** out_context) {
  if (!out_context) {
    return Error("NULL group context output");
  }
  *out_context = nullptr;
  if (options && (!Valid(options) ||
                  (options->script_uri && !ServiceName(options->script_uri) &&
                   !AbsoluteURI(options->script_uri)) ||
                  (options->package_config_uri &&
                   std::strncmp(options->package_config_uri, "file:/", 6)) ||
                  (options->native_assets_base_file &&
                   !AbsolutePath(options->native_assets_base_file)))) {
    return Error("Invalid DM group options, URI or native assets base path");
  }
  std::lock_guard<std::mutex> guard(embedder_lock);
  if (embedder_phase != EmbedderPhase::ready) {
    return Error("DM embedder is not ready");
  }
  auto* group = new DM_IsolateGroupContext;
  if (options) {
    if (options->script_uri) {
      group->script = options->script_uri;
    }
    group->packages =
        options->package_config_uri ? options->package_config_uri : "";
    if (options->native_assets_base_file) {
      group->asset_base = options->native_assets_base_file;
    } else if (group->script.rfind("file:", 0) == 0) {
      auto path = dart::bin::File::UriToPath(group->script.c_str());
      if (!path || !AbsolutePath(path.get())) {
        delete group;
        return Error("Invalid absolute file URI for native assets");
      }
      group->asset_base = path.get();
    }
  }
  ++live_groups;
  *out_context = group;
  return nullptr;
}

char* DM_CreateIsolateContext(DM_IsolateGroupContext* group,
                              const DM_IsolateOptions* options,
                              DM_IsolateContext** out_context) {
  if (!out_context) {
    return Error("NULL isolate context output");
  }
  *out_context = nullptr;
  if (!group || !IOReady() ||
      (options &&
       (!Valid(options) || options->role > DM_ISOLATE_KERNEL_SERVICE ||
        (options->flags & ~UINT64_C(15))))) {
    return Error("Invalid DM isolate options or embedder state");
  }
  const auto role = options ? options->role : DM_ISOLATE_APPLICATION;
  if ((role == DM_ISOLATE_APPLICATION && ServiceName(group->script)) ||
      (role == DM_ISOLATE_VM_SERVICE &&
       group->script != DART_VM_SERVICE_ISOLATE_NAME) ||
      (role == DM_ISOLATE_KERNEL_SERVICE &&
       group->script != DART_KERNEL_ISOLATE_NAME)) {
    return Error("Isolate role does not match group script URI");
  }
  const uint64_t flags = options ? options->flags : 0;
  if (((flags & DM_ISOLATE_NETWORK_PROFILING) &&
       !DM_HasCapability(DM_CAPABILITY_NETWORK_PROFILING)) ||
      ((flags & DM_ISOLATE_MICROTASK_PROFILING) &&
       !DM_HasCapability(DM_CAPABILITY_MICROTASK_PROFILING))) {
    return Error("Requested isolate profiling is unavailable in this build");
  }
  if (options && options->namespace_root &&
      (!AbsolutePath(options->namespace_root) ||
       !DM_HasCapability(DM_CAPABILITY_FILESYSTEM_NAMESPACE))) {
    return Error("Filesystem namespace is unsupported or not absolute");
  }
  auto* context = new DM_IsolateContext;
  context->group = group;
  context->role = role;
  context->flags = flags;
  if (options && options->namespace_root) {
    context->namespace_root = options->namespace_root;
  }
  {
    std::lock_guard<std::mutex> guard(group->lock);
    ++group->references;
  }
  *out_context = context;
  return nullptr;
}

char* DM_SetupNativeAssets(DM_IsolateGroupContext* group,
                           const DM_NativeAssetsOptions* options) {
  if (!group || !IOReady() || !Dart_CurrentIsolate() ||
      (options &&
       (!Valid(options) || options->mode > DM_NATIVE_ASSETS_HOST_INSTALLED))) {
    return Error("Invalid native assets options or no current isolate");
  }
  const auto mode = options ? options->mode : DM_NATIVE_ASSETS_DEFAULT;
  const auto* callbacks = options ? options->callbacks : nullptr;
  if ((mode == DM_NATIVE_ASSETS_CUSTOM) != (callbacks != nullptr)) {
    return Error(
        "CUSTOM mode requires callbacks; other modes require NULL callbacks");
  }
  NativeAssetsApi assets{};
  if (callbacks) {
    if ((callbacks->contains_asset != nullptr) !=
            (callbacks->dlopen_asset != nullptr) ||
        ((callbacks->dlopen || callbacks->dlopen_asset) &&
         !callbacks->available_assets)) {
      return Error("Invalid native assets asset-id callback combination");
    }
    assets = *callbacks;
  } else {
    assets.dlopen_absolute = dart::bin::NativeAssets::DlopenAbsolute;
    assets.dlopen_relative = OpenRelativeAsset;
    assets.dlopen_system = dart::bin::NativeAssets::DlopenSystem;
    assets.dlopen_executable = dart::bin::NativeAssets::DlopenExecutable;
    assets.dlopen_process = dart::bin::NativeAssets::DlopenProcess;
    assets.dlsym = dart::bin::NativeAssets::Dlsym;
    assets.dlclose = dart::bin::NativeAssets::Dlclose;
  }
  const auto id = Dart_CurrentIsolateGroupId();
  std::lock_guard<std::mutex> guard(group->lock);
  if (group->assets_ready) {
    return Error("Native assets have already been installed for this group");
  }
  {
    std::lock_guard<std::mutex> registry(groups_lock);
    if (!groups.emplace(id, group).second) {
      return Error("Dart isolate group is already bound to another DM context");
    }
  }
  group->group_id = id;
  if (mode != DM_NATIVE_ASSETS_HOST_INSTALLED) {
    Dart_InitializeNativeAssetsResolver(&assets);
  }
  group->assets_ready = true;
  return nullptr;
}

Dart_Handle DM_SetupCoreLibraries(DM_IsolateContext* context,
                                  const DM_LibraryHooks* hooks) {
  auto result = CheckIsolate(context, IsolatePhase::fresh);
  if (Dart_IsError(result)) {
    return result;
  }
  if (hooks && !Valid(hooks)) {
    return Dart_NewApiError("Invalid DM_LibraryHooks size or version");
  }
  context->isolate = Dart_CurrentIsolate();
  context->phase = IsolatePhase::failed;
  dart::bin::DartIoSettings io;
  io.disable_exit = !(context->flags & DM_ISOLATE_ALLOW_EXIT);
  io.enable_network_profiling = context->flags & DM_ISOLATE_NETWORK_PROFILING;
  io.script_uri = context->group->script.c_str();
  if (!context->namespace_root.empty()) {
    io.namespace_root =
        Dart_NewStringFromCString(context->namespace_root.c_str());
    if (Dart_IsError(io.namespace_root)) {
      return io.namespace_root;
    }
  }
  if (hooks) {
    io.http_connection_hook =
        hooks->http_connection_hook && !Dart_IsNull(hooks->http_connection_hook)
            ? hooks->http_connection_hook
            : nullptr;
    io.locale_name_callback =
        hooks->locale_name_callback && !Dart_IsNull(hooks->locale_name_callback)
            ? hooks->locale_name_callback
            : nullptr;
  }
  result = dart::bin::DartUtils::SetupCoreLibraries(
      context->role == DM_ISOLATE_VM_SERVICE,
      context->flags & DM_ISOLATE_TRACE_LOADING,
      context->flags & DM_ISOLATE_MICROTASK_PROFILING, io);
  if (Dart_IsError(result)) {
    return result;
  }
  context->phase = IsolatePhase::core_ready;
  return Dart_Null();
}

Dart_Handle DM_SetupLibraryContext(DM_IsolateContext* context) {
  auto result = CheckIsolate(context, IsolatePhase::core_ready);
  if (Dart_IsError(result)) {
    return result;
  }
  context->phase = IsolatePhase::failed;
  auto config = dart::bin::DartUtils::SetupPackageConfig(
      context->group->packages.empty() ? nullptr
                                       : context->group->packages.c_str());
  if (Dart_IsError(config)) {
    return config;
  }
  Dart_Handle args[] = {
      config,
      Dart_NewStringFromCString(
          dart::bin::DartUtils::original_working_directory),
      Dart_NewStringFromCString(context->group->script.c_str())};
  for (auto arg : args) {
    if (Dart_IsError(arg)) {
      return arg;
    }
  }
  result = Dart_Invoke(dart::bin::DartUtils::LookupBuiltinLib(),
                       Dart_NewStringFromCString("_Init"), 3, args);
  if (Dart_IsError(result)) {
    return result;
  }
  context->phase = IsolatePhase::ready;
  return Dart_Null();
}

Dart_Handle DM_InitializeIsolate(DM_IsolateContext* context,
                                 const DM_LibraryHooks* hooks) {
  auto result = DM_SetupCoreLibraries(context, hooks);
  return Dart_IsError(result) ? result : DM_SetupLibraryContext(context);
}

void DM_OnIsolateShutdown(DM_IsolateContext* context) {
  if (!context || context->phase == IsolatePhase::shutdown) {
    return;
  }
  if (context->isolate && context->isolate != Dart_CurrentIsolate()) {
    std::abort();
  }
  if (context->isolate_library || context->drain_name) {
    Dart_EnterScope();
    ReleaseHandles(context);
    Dart_ExitScope();
  }
  context->phase = IsolatePhase::shutdown;
}

void DM_OnIsolateCleanup(DM_IsolateContext* context) {
  if (!context) {
    return;
  }
  if (context->isolate_library || context->drain_name ||
      (context->isolate && context->phase != IsolatePhase::shutdown)) {
    std::abort();  // The host skipped its live-isolate shutdown notification.
  }
  auto* group = context->group;
  {
    std::lock_guard<std::mutex> guard(group->lock);
    --group->references;
  }
  delete context;
}

void DM_AbortIsolateInitialization(DM_IsolateContext* context) {
  if (!context) {
    return;
  }
  DM_OnIsolateShutdown(context);
  DM_OnIsolateCleanup(context);
}

char* DM_OnIsolateGroupCleanup(DM_IsolateGroupContext* group) {
  if (!group) {
    return Error("NULL DM group context");
  }
  // No callbacks can acquire a new context after the host initiates group
  // cleanup. Never hold a group lock while waiting on the global lifecycle
  // lock.
  {
    std::lock_guard<std::mutex> guard(group->lock);
    if (group->references) {
      return Error("DM group context still has live isolate references");
    }
  }
  {
    std::lock_guard<std::mutex> registry(groups_lock);
    if (group->assets_ready) {
      groups.erase(group->group_id);
    }
  }
  {
    std::lock_guard<std::mutex> guard(embedder_lock);
    --live_groups;
  }
  delete group;
  return nullptr;
}

Dart_Handle DM_StartMain(DM_IsolateContext* context, Dart_Handle arguments) {
  auto result = CheckIsolate(context, IsolatePhase::ready);
  if (Dart_IsError(result)) {
    return result;
  }
  if (context->role != DM_ISOLATE_APPLICATION || context->main_started ||
      !arguments) {
    return Dart_NewApiError(
        "Main needs application context, arguments, and a single invocation");
  }
  auto root = Dart_RootLibrary();
  if (Dart_IsError(root)) {
    return root;
  }
  auto entry = Dart_GetField(root, Dart_NewStringFromCString("main"));
  if (Dart_IsError(entry)) {
    return entry;
  }
  auto library = Dart_LookupLibrary(Dart_NewStringFromCString("dart:isolate"));
  if (Dart_IsError(library)) {
    return library;
  }
  Dart_Handle args[] = {entry, arguments};
  result = Dart_Invoke(library, Dart_NewStringFromCString("_startMainIsolate"),
                       2, args);
  if (Dart_IsError(result)) {
    return result;
  }
  context->main_started = true;
  return Dart_Null();
}

Dart_Handle DM_DrainMicrotasks(DM_IsolateContext* context) {
  auto result = CheckIsolate(context, IsolatePhase::ready);
  if (Dart_IsError(result)) {
    return result;
  }
  if (!context->isolate_library) {
    auto library =
        Dart_LookupLibrary(Dart_NewStringFromCString("dart:isolate"));
    if (Dart_IsError(library)) {
      return library;
    }
    auto name = Dart_NewStringFromCString("_runPendingImmediateCallback");
    if (Dart_IsError(name)) {
      return name;
    }
    context->isolate_library = Dart_NewPersistentHandle(library);
    context->drain_name = Dart_NewPersistentHandle(name);
  }
  result =
      Dart_Invoke(Dart_HandleFromPersistent(context->isolate_library),
                  Dart_HandleFromPersistent(context->drain_name), 0, nullptr);
  return Dart_IsError(result) ? result : Dart_Null();
}

char* DM_GetExitCode(int64_t* out_code) {
  if (!out_code) {
    return Error("NULL exit code output");
  }
  *out_code = 0;
  if (!IOReady()) {
    return Error("Dart IO is not initialized");
  }
  *out_code = dart::bin::Process::GlobalExitCode();
  return nullptr;
}

char* DM_CreateVMServiceIsolate(const DM_IsolateCreationData* creation,
                                const DM_VMServiceOptions* options,
                                const uint8_t* snapshot_data,
                                const uint8_t* snapshot_instructions,
                                DM_IsolateCreationResult* out_result) {
  if (!out_result) {
    return Error("NULL service creation output");
  }
  *out_result = {nullptr, false};
#ifdef PRODUCT
  (void)creation;
  (void)options;
  (void)snapshot_data;
  (void)snapshot_instructions;
  return Error("VM service is unavailable in this Product build");
#else
  if (!IOReady() || Dart_CurrentIsolate() || !Valid(creation) ||
      !creation->context || !creation->flags || !creation->script_uri ||
      std::strcmp(creation->script_uri, DART_VM_SERVICE_ISOLATE_NAME) ||
      creation->context->role != DM_ISOLATE_VM_SERVICE ||
      creation->context->phase != IsolatePhase::fresh ||
      creation->context->group->assets_ready || !snapshot_data ||
      !snapshot_instructions ||
      (options &&
       (!Valid(options) || (options->flags & ~UINT64_C(15)) ||
        options->port < -1 || options->port > 65535 ||
        (options->info_file && !AbsolutePath(options->info_file))))) {
    return Error("Invalid service creation data, options, snapshots or stage");
  }
  {
    std::lock_guard<std::mutex> guard(service_lock);
    if (service_reserved) {
      return Error("A DM VM service has already been created or attempted");
    }
    service_reserved = true;
    service_uri.clear();
  }
  // Copy flags and strings: the caller may have supplied VM-owned storage.
  Dart_IsolateFlags flags = *creation->flags;
  flags.load_vmservice_library = true;
  const std::string address =
      options && options->address ? options->address : "127.0.0.1";
  const std::string info_file =
      options && options->info_file ? options->info_file : "";
  const auto service_flags = options ? options->flags : 0;
  const int port = options ? options->port : 0;
  char* error = nullptr;
  Dart_Isolate isolate = Dart_CreateIsolateGroup(
      creation->script_uri, creation->debug_name, snapshot_data,
      snapshot_instructions, &flags, creation->isolate_group_data,
      creation->isolate_data, &error);
  if (!isolate) {
    return error ? error : Error("VM service isolate creation failed");
  }
  out_result->callback_data_transferred = true;
  // From here on shutdown callbacks can free creation->context and host data.
  auto* context = creation->context;
  error = DM_SetupNativeAssets(context->group, nullptr);
  Dart_EnterScope();
  if (!error) {
    context->isolate = isolate;
    context->phase = IsolatePhase::failed;
    if (!dart::bin::VmService::Setup(
            address.c_str(), port,
            service_flags & DM_VM_SERVICE_DISABLE_ORIGIN_CHECK,
            service_flags & DM_VM_SERVICE_DISABLE_AUTH,
            info_file.empty() ? nullptr : info_file.c_str(), false,
            service_flags & DM_VM_SERVICE_DETERMINISTIC,
            service_flags & DM_VM_SERVICE_PORT_FALLBACK, false, false, true,
            false, false, nullptr)) {
      error = Error(dart::bin::VmService::GetErrorMessage());
    } else {
      auto library =
          Dart_LookupLibrary(Dart_NewStringFromCString("dart:vmservice_io"));
      auto result =
          Dart_IsError(library)
              ? library
              : Dart_SetNativeResolver(library, ServiceResolver, nullptr);
      if (Dart_IsError(result)) {
        error = Error(Dart_GetError(result));
      } else {
        context->phase = IsolatePhase::ready;
      }
    }
  }
  Dart_ExitScope();
  if (error) {
    Dart_ShutdownIsolate();
    // callback_data_transferred stays true even if callbacks already ran.
    return error;
  }
  Dart_ExitIsolate();
  out_result->isolate = isolate;
  return nullptr;
#endif
}

char* DM_CreateVMServiceIsolateFromKernel(
    const DM_IsolateCreationData* creation, const DM_VMServiceOptions* options,
    const uint8_t* kernel, intptr_t kernel_size,
    DM_IsolateCreationResult* out_result) {
  (void)creation;
  (void)options;
  (void)kernel;
  (void)kernel_size;
  if (out_result) {
    *out_result = {nullptr, false};
  }
  return Error("Kernel VM service is not compiled into the DM AOT runtime");
}

char* DM_CreateKernelServiceIsolate(const DM_IsolateCreationData* creation,
                                    const uint8_t* kernel, intptr_t kernel_size,
                                    DM_IsolateCreationResult* out_result) {
  (void)creation;
  (void)kernel;
  (void)kernel_size;
  if (out_result) {
    *out_result = {nullptr, false};
  }
  return Error("Kernel service is not compiled into the DM AOT runtime");
}

char* DM_GetVMServiceUri(char* buffer, size_t capacity, size_t* required) {
  if (required) {
    *required = 0;
  }
  if (!required || (!buffer && capacity)) {
    return Error("Invalid service URI buffer or required output");
  }
  if (buffer && capacity) {
    buffer[0] = 0;
  }
  if (!DM_HasCapability(DM_CAPABILITY_VM_SERVICE_AOT)) {
    return Error("VM service is unavailable in this build");
  }
  std::lock_guard<std::mutex> guard(service_lock);
  if (service_uri.empty()) {
    return nullptr;
  }
  *required = service_uri.size() + 1;
  if (!buffer && !capacity) {
    return nullptr;
  }
  if (capacity < *required) {
    return Error("VM service URI buffer is too small");
  }
  std::memcpy(buffer, service_uri.c_str(), *required);
  return nullptr;
}

char* DM_SetCaptureStdout(bool enabled) {
  if (!IOReady()) {
    return Error("Dart IO is not initialized");
  }
  dart::bin::SetCaptureStdout(enabled);
  return nullptr;
}

char* DM_SetCaptureStderr(bool enabled) {
  if (!IOReady()) {
    return Error("Dart IO is not initialized");
  }
  dart::bin::SetCaptureStderr(enabled);
  return nullptr;
}

bool DM_ServiceStreamListen(const char* id) {
  char* error;
  if (id && !std::strcmp(id, "Stdout")) {
    error = DM_SetCaptureStdout(true);
  } else if (id && !std::strcmp(id, "Stderr")) {
    error = DM_SetCaptureStderr(true);
  } else {
    return false;
  }
  const bool success = error == nullptr;
  std::free(error);
  return success;
}

void DM_ServiceStreamCancel(const char* id) {
  char* error = nullptr;
  if (id && !std::strcmp(id, "Stdout")) {
    error = DM_SetCaptureStdout(false);
  } else if (id && !std::strcmp(id, "Stderr")) {
    error = DM_SetCaptureStderr(false);
  }
  std::free(error);
}

void DM_GetIOEmbedderInformation(Dart_EmbedderInformation* info) {
  info->version = DART_EMBEDDER_INFORMATION_CURRENT_VERSION;
  info->name = embedder_name.c_str();
  dart::bin::Process::GetRSSInformation(&info->max_rss, &info->current_rss);
}

char* DM_OpenNativeLibrary(const DM_NativeLibraryOptions* options,
                           DM_NativeLibrary** out_library) {
  if (!out_library) {
    return Error("NULL native library output");
  }
  *out_library = nullptr;
  if (!Valid(options) || options->kind > DM_NATIVE_LIBRARY_PROCESS ||
      (options->kind != DM_NATIVE_LIBRARY_RELATIVE &&
       options->base_file_path)) {
    return Error("Invalid native library options");
  }
  char* error = nullptr;
  void* handle = nullptr;
  switch (options->kind) {
    case DM_NATIVE_LIBRARY_ABSOLUTE:
      if (!AbsolutePath(options->path)) {
        return Error("Native library path must be absolute");
      }
      handle = dart::bin::NativeAssets::DlopenAbsolute(options->path, &error);
      break;
    case DM_NATIVE_LIBRARY_RELATIVE:
      if (!options->path || !*options->path || AbsolutePath(options->path) ||
          !AbsolutePath(options->base_file_path)) {
        return Error(
            "Relative library requires relative path and absolute base file");
      }
      handle = dart::bin::NativeAssets::DlopenRelative(
          options->path, options->base_file_path, &error);
      break;
    case DM_NATIVE_LIBRARY_SYSTEM:
      if (!options->path || !*options->path) {
        return Error("Native system library name must be nonempty");
      }
      handle = dart::bin::NativeAssets::DlopenSystem(options->path, &error);
      break;
    case DM_NATIVE_LIBRARY_EXECUTABLE:
    case DM_NATIVE_LIBRARY_PROCESS:
      if (options->path) {
        return Error("Process/executable lookup does not accept a path");
      }
      handle = options->kind == DM_NATIVE_LIBRARY_PROCESS
                   ? dart::bin::NativeAssets::DlopenProcess(&error)
                   : dart::bin::NativeAssets::DlopenExecutable(&error);
      break;
  }
  if (error) {
    return error;
  }
  *out_library = new DM_NativeLibrary{handle, options->kind};
  return nullptr;
}

char* DM_LookupNativeSymbol(DM_NativeLibrary* library, const char* symbol,
                            void** out_address) {
  if (!out_address) {
    return Error("NULL native symbol output");
  }
  *out_address = nullptr;
  if (!library || !symbol || !*symbol) {
    return Error(
        "Native symbol lookup requires live library and nonempty name");
  }
  char* error = nullptr;
  void* address =
      dart::bin::NativeAssets::Dlsym(library->handle, symbol, &error);
  if (!error) {
    *out_address = address;
  }
  return error;
}

char* DM_CloseNativeLibrary(DM_NativeLibrary* library) {
  if (!library) {
    return Error("NULL native library");
  }
  char* error = nullptr;
  if (library->kind != DM_NATIVE_LIBRARY_PROCESS) {
    dart::bin::NativeAssets::Dlclose(library->handle, &error);
  }
  if (!error) {
    delete library;
  }
  return error;
}

}  // extern "C"

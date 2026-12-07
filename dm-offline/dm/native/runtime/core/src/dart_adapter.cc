#include "dart_adapter.h"

#include <algorithm>
#include <climits>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <unordered_set>

#include "bin/dartutils.h"
#include "bin/directory.h"
#include "bin/file.h"
#include "bin/file_system_watcher.h"
#include "bin/io_service.h"
#include "bin/platform.h"
#include "bin/process.h"
#include "bin/security_context.h"
#include "bin/socket.h"
#include "dm_runtime.h"
#include "include/bin/dart_io_api.h"
#include "include/bin/native_assets_api.h"
#include "include/dart_embedder_api.h"
#include "process_initialization.h"

namespace dm::dart_adapter {

struct GroupState {
  std::mutex lock;
  bool closing = false, allow_exit;
  size_t pending_cleanup = 0;
  std::string script, packages, asset_base;
  std::unordered_set<Dart_Isolate> children;
  std::function<void()> wake;
};

namespace {

std::vector<std::string> runtime_flags;
std::string executable_name;
std::string resolved_executable, root_certs_file, root_certs_cache,
    namespace_root, script_override, packages_override, cleanup_directory,
    exit_depfile, exit_depfile_target;
std::vector<std::string> executable_arguments;
std::vector<char*> executable_argv;

uint32_t runtime_options_flags = 0;
bool network_profiling = false, profile_microtasks = false;

// Each stage owns everything acquired by earlier stages. Cleanup walks this
// state backwards; failed VM cleanup deliberately leaves IO alive.
enum class InitializationStage { empty, io_ready, vm_ready };

InitializationStage initialization_stage = InitializationStage::empty;

bool CleanupVMAndIO(std::string* failure) {
  // VM shutdown may still use IO (service isolate, timeline flush, callbacks).
  if (initialization_stage == InitializationStage::vm_ready) {
    char* error = Dart_Cleanup();
    if (error) {
      *failure = error;
      std::free(error);
      return false;
    }
    initialization_stage = InitializationStage::io_ready;
  }
  if (initialization_stage == InitializationStage::io_ready) {
    // CleanupDartIo also terminates the subprocess exit-code worker.
    dart::embedder::Cleanup();
    initialization_stage = InitializationStage::empty;
  }
  return true;
}

bool ExitActions(int64_t code, std::string* failure, bool hard_exit = false) {
  if (!cleanup_directory.empty()) {
    dart::bin::Directory::Delete(nullptr, cleanup_directory.c_str(), true);
  }
  if (hard_exit && code == 0 && !exit_depfile.empty()) {
    FILE* file = std::fopen(exit_depfile.c_str(), "w");
    if (!file) {
      *failure = "Unable to open snapshot depfile: " + exit_depfile;
      return false;
    }
    bool ok = std::fprintf(file, "%s: \n", exit_depfile_target.c_str()) >= 0;
    if (std::fclose(file)) {
      ok = false;
    }
    if (!ok) {
      *failure = "Unable to write snapshot depfile: " + exit_depfile;
      return false;
    }
  }
  return true;
}

void HardExitActions(int64_t code) {
  std::string failure;
  if (!ExitActions(code, &failure, true)) {
    std::fprintf(stderr, "%s\n", failure.c_str());
    std::_Exit(255);
  }
}

struct ChildData {
  std::shared_ptr<GroupState> group;
};

using GroupData = std::shared_ptr<GroupState>;

// Match the standalone Dart embedder. The base belongs to this isolate group,
// so independent sessions and spawned groups never share an executable path.
void* OpenRelativeAsset(const char* path, char** error) {
  auto* group = static_cast<GroupData*>(Dart_CurrentIsolateGroupData());
  return dart::bin::NativeAssets::DlopenRelative(
      path,
      group && !(*group)->asset_base.empty() ? (*group)->asset_base.c_str()
                                             : nullptr,
      error);
}

void InitializeNativeAssets() {
  NativeAssetsApi assets{};
  assets.dlopen_absolute = dart::bin::NativeAssets::DlopenAbsolute;
  assets.dlopen_relative = OpenRelativeAsset;
  assets.dlopen_system = dart::bin::NativeAssets::DlopenSystem;
  assets.dlopen_executable = dart::bin::NativeAssets::DlopenExecutable;
  assets.dlopen_process = dart::bin::NativeAssets::DlopenProcess;
  assets.dlsym = dart::bin::NativeAssets::Dlsym;
  assets.dlclose = dart::bin::NativeAssets::Dlclose;
  Dart_InitializeNativeAssetsResolver(&assets);
}

bool InitializeChild(void** child_data, char** error) {
  auto* handle = static_cast<GroupData*>(Dart_CurrentIsolateGroupData());
  if (!handle) {
    *error = strdup("No business session for this isolate");
    return false;
  }
  auto group = *handle;

  // Register before initialization; BeginClose serializes against all spawns.
  {
    std::lock_guard<std::mutex> guard(group->lock);
    if (group->closing) {
      *error = strdup("Session is closing");
      return false;
    }
    group->children.insert(Dart_CurrentIsolate());
    ++group->pending_cleanup;
    *child_data = new ChildData{group};
  }
  Dart_EnterScope();
  auto result = SetupCoreLibraries(group->allow_exit, group->script.c_str(),
                                   group->packages.c_str());
  if (Dart_IsError(result)) {
    *error = strdup(Dart_GetError(result));
  }
  bool ok = !Dart_IsError(result);
  Dart_ExitScope();
  if (!ok) {
    // The VM only installs child_data after a successful callback.
    std::lock_guard<std::mutex> guard(group->lock);
    group->children.erase(Dart_CurrentIsolate());
    --group->pending_cleanup;
    delete static_cast<ChildData*>(*child_data);
    *child_data = nullptr;
  }
  return ok;
}

void ShutdownChild(void*, void* data) {
  if (!data) {
    return;
  }
  auto group = static_cast<ChildData*>(data)->group;
  std::lock_guard<std::mutex> guard(group->lock);
  group->children.erase(Dart_CurrentIsolate());
}

void CleanupChild(void*, void* data) {
  if (!data) {
    return;
  }
  auto* child = static_cast<ChildData*>(data);
  auto group = child->group;
  bool wake;
  {
    std::lock_guard<std::mutex> guard(group->lock);
    --group->pending_cleanup;
    wake = group->closing && !group->pending_cleanup;
  }
  delete child;
  if (wake) {
    group->wake();
  }
}

void CleanupGroup(void* data) {
  delete static_cast<GroupData*>(data);
}
#ifndef PRODUCT
std::mutex service_lock;
std::string service_uri;
bool service_enabled = false;
uint16_t service_port = 0;
std::string service_address = "127.0.0.1", service_info_file;
uint32_t service_flags = 0;
const uint8_t* service_data = nullptr;
const uint8_t* service_text = nullptr;

bool ListenStream(const char* id) {
  if (!std::strcmp(id, "Stdout")) {
    dart::bin::SetCaptureStdout(true);
    return true;
  }
  if (!std::strcmp(id, "Stderr")) {
    dart::bin::SetCaptureStderr(true);
    return true;
  }
  return false;
}

void CancelStream(const char* id) {
  if (!std::strcmp(id, "Stdout")) {
    dart::bin::SetCaptureStdout(false);
  }
  if (!std::strcmp(id, "Stderr")) {
    dart::bin::SetCaptureStderr(false);
  }
}

void EmbedderInformation(Dart_EmbedderInformation* info) {
  info->version = DART_EMBEDDER_INFORMATION_CURRENT_VERSION;
  info->name = "dm";
  dart::bin::Process::GetRSSInformation(&info->max_rss, &info->current_rss);
}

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

Dart_Isolate CreateGroup(const char* uri, const char* main, const char*,
                         const char*, Dart_IsolateFlags* flags, void*,
                         char** error) {
  if (std::strcmp(uri, DART_VM_SERVICE_ISOLATE_NAME)) {
    *error = strdup("dm does not support unmanaged child isolate groups");
    return nullptr;
  }
  dart::embedder::IsolateCreationData data{uri, main, flags, nullptr, nullptr};
  dart::embedder::VmServiceConfiguration config{};
  config.ip = service_address.c_str();
  config.port = (service_flags & DM_SERVICE_NO_AUTOSTART) ? -1 : service_port;
  config.write_service_info_filename =
      service_info_file.empty() ? nullptr : service_info_file.c_str();
  config.disable_auth_codes = service_flags & DM_SERVICE_DISABLE_AUTH;
  config.disable_origin_check = service_flags & DM_SERVICE_DISABLE_ORIGIN_CHECK;
  config.deterministic = service_flags & DM_SERVICE_DETERMINISTIC;
  auto isolate = dart::embedder::CreateVmServiceIsolate(
      data, config, service_data, service_text, error);
  if (isolate) {
    Dart_EnterIsolate(isolate);
    Dart_EnterScope();
    auto library =
        Dart_LookupLibrary(Dart_NewStringFromCString("dart:vmservice_io"));
    auto result = Dart_SetNativeResolver(library, ServiceResolver, nullptr);
    if (!Dart_IsError(result)) {
      result = Dart_SetField(
          library, Dart_NewStringFromCString("_enableServicePortFallback"),
          Dart_NewBoolean(service_flags & DM_SERVICE_PORT_FALLBACK));
    }
    if (Dart_IsError(result)) {
      *error = strdup(Dart_GetError(result));
      Dart_ExitScope();
      Dart_ShutdownIsolate();
      return nullptr;
    }
    Dart_ExitScope();
    Dart_ExitIsolate();
  }
  return isolate;
}
#else
Dart_Isolate CreateGroup(const char*, const char*, const char*, const char*,
                         Dart_IsolateFlags*, void*, char** error) {
  *error = strdup("Loading another AOT program is not supported");
  return nullptr;
}
#endif

}  // namespace

std::shared_ptr<GroupState> NewGroup(bool allow_exit, std::string script,
                                     std::string packages,
                                     std::function<void()> wake) {
  auto group = std::make_shared<GroupState>();
  group->allow_exit = allow_exit;
  group->script = std::move(script);
  group->packages = std::move(packages);
  group->wake = std::move(wake);

  // NativeAssets::DlopenRelative takes a filesystem path, not an escaped URI.
  // Standalone supplies the canonical executable URI, including spaces/UTF-8.
  if (group->script.rfind("file:", 0) == 0) {
    auto path = dart::bin::File::UriToPath(group->script.c_str());
    if (path) {
      group->asset_base = path.get();
    }
  }
  return group;
}

Dart_Isolate CreateRoot(const std::shared_ptr<GroupState>& group,
                        const uint8_t* data, const uint8_t* text,
                        Dart_IsolateFlags* flags, char** error) {
  auto* handle = new GroupData(group);
  flags->is_system_isolate = runtime_options_flags & DM_RUNTIME_SYSTEM_ISOLATE;
  auto isolate =
      Dart_CreateIsolateGroup(group->script.c_str(), "business", data, text,
                              flags, handle, nullptr, error);

  // The VM owns group data after a successful creation.
  if (!isolate) {
    delete handle;
  } else {
    InitializeNativeAssets();
  }
  return isolate;
}

void BeginClose(const std::shared_ptr<GroupState>& group) {
  if (!group) {
    return;
  }
  std::lock_guard<std::mutex> guard(group->lock);
  group->closing = true;
  for (auto child : group->children) {
    Dart_KillIsolate(child);
  }
}

bool ChildrenClosed(const std::shared_ptr<GroupState>& group) {
  if (!group) {
    return true;
  }
  std::lock_guard<std::mutex> guard(group->lock);
  return !group->pending_cleanup;
}

int32_t ConfigureRuntime(const DmRuntimeOptions& options) {
  if (options.flags & ~4095u) {
    return DM_INVALID_ARGUMENT;
  }
#if !defined(__linux__)
  // Upstream's Apple namespace backend aborts; reject unsupported use before
  // initialization rather than letting the host enter that backend.
  if (options.namespace_root) {
    return DM_NOT_SUPPORTED;
  }
#endif
#ifdef PRODUCT
  if ((options.flags &
       (DM_RUNTIME_NETWORK_PROFILING | DM_RUNTIME_PROFILE_MICROTASKS)) ||
      options.service) {
    return DM_NOT_SUPPORTED;
  }
#endif
  if (options.exit_depfile && !options.exit_depfile_target) {
    return DM_INVALID_ARGUMENT;
  }
  if (options.vm_flag_count && !options.vm_flags) {
    return DM_INVALID_ARGUMENT;
  }
  if (options.executable_argument_count && !options.executable_arguments) {
    return DM_INVALID_ARGUMENT;
  }
  std::vector<std::string> arguments;
  for (uint32_t i = 0; i < options.executable_argument_count; ++i) {
    if (!options.executable_arguments[i]) {
      return DM_INVALID_ARGUMENT;
    }
    arguments.emplace_back(options.executable_arguments[i]);
  }
  std::vector<std::string> flags;
  for (uint32_t i = 0; i < options.vm_flag_count; ++i) {
    if (!options.vm_flags[i]) {
      return DM_INVALID_ARGUMENT;
    }
    std::string flag(options.vm_flags[i]);
    if (flag.rfind("--", 0) || flag.size() > 4096) {
      return DM_INVALID_ARGUMENT;
    }
    auto name = flag.substr(2, flag.find('=') == std::string::npos
                                   ? std::string::npos
                                   : flag.find('=') - 2);
    std::replace(name.begin(), name.end(), '-', '_');
    if (name.rfind("no_", 0) == 0) {
      name = name.substr(3);
    }
    if (name == "precompilation" || name == "precompiled_mode" ||
        name == "enable_asserts" || name == "product" ||
        name == "support_mirrors" || name == "pause_isolates_on_start" ||
        name == "pause_isolates_on_exit" ||
        name == "pause_isolates_on_unhandled_exceptions" ||
        name == "enable_service" || name == "enable_vm_service" ||
        name == "help" || name == "version" || name == "observe" ||
        name.find("reload") != std::string::npos ||
        name.rfind("snapshot", 0) == 0) {
      return DM_NOT_SUPPORTED;
    }
    flags.push_back(std::move(flag));
  }
  if (options.service) {
    const auto& config = *options.service;
    if (config.struct_size != sizeof(config) ||
        config.abi_version != DM_ABI_VERSION || config.reserved ||
        (config.flags &
         ~(DM_SERVICE_DISABLE_AUTH | DM_SERVICE_DISABLE_ORIGIN_CHECK |
           DM_SERVICE_DETERMINISTIC | DM_SERVICE_PORT_FALLBACK |
           DM_SERVICE_NO_AUTOSTART))) {
      return DM_INVALID_ARGUMENT;
    }
#ifndef PRODUCT
    service_port = config.port;
    service_enabled = true;
    service_address = config.address ? config.address : "127.0.0.1";
    service_info_file = config.info_file ? config.info_file : "";
    service_flags = config.flags;
#endif
  }
  runtime_flags = std::move(flags);
  executable_name = options.executable ? options.executable : "";
  executable_arguments = std::move(arguments);
  resolved_executable =
      options.resolved_executable ? options.resolved_executable : "";
  root_certs_file = options.root_certs_file ? options.root_certs_file : "";
  root_certs_cache = options.root_certs_cache ? options.root_certs_cache : "";
  namespace_root = options.namespace_root ? options.namespace_root : "";
  script_override =
      options.script_uri_override ? options.script_uri_override : "";
  packages_override =
      options.packages_override ? options.packages_override : "";
  cleanup_directory =
      options.cleanup_directory ? options.cleanup_directory : "";
  exit_depfile = options.exit_depfile ? options.exit_depfile : "";
  exit_depfile_target =
      options.exit_depfile_target ? options.exit_depfile_target : "";
  runtime_options_flags = options.flags;
  network_profiling = options.flags & DM_RUNTIME_NETWORK_PROFILING;
  profile_microtasks = options.flags & DM_RUNTIME_PROFILE_MICROTASKS;
  return DM_OK;
}

bool Cleanup(std::string* failure) {
  // Process::GlobalExitCode takes an IO-owned mutex. It is unavailable before
  // InitOnce and after rollback/cleanup, so do not query it on an empty state.
  if (initialization_stage == InitializationStage::empty) {
    return true;
  }
  const int64_t exit_code = dart::bin::Process::GlobalExitCode();
  if (!CleanupVMAndIO(failure)) {
    return false;
  }
  return ExitActions(exit_code, failure);
}

int32_t ConfigureService(uint16_t port) {
#ifdef PRODUCT
  (void)port;
  return DM_NOT_SUPPORTED;
#else
  service_port = port;
  service_enabled = true;
  return DM_OK;
#endif
}

int32_t ServiceUri(char* buffer, uint64_t capacity, uint64_t* required) {
#ifdef PRODUCT
  (void)buffer;
  (void)capacity;
  (void)required;
  return DM_NOT_SUPPORTED;
#else
  if (!required || (!buffer && capacity)) {
    return DM_INVALID_ARGUMENT;
  }
  std::lock_guard<std::mutex> guard(service_lock);
  *required = service_uri.size() + 1;
  if (service_uri.empty()) {
    return DM_NOT_READY;
  }
  if (capacity < *required) {
    return DM_INVALID_ARGUMENT;
  }
  std::memcpy(buffer, service_uri.c_str(), *required);
  return DM_OK;
#endif
}

namespace {

// These helpers follow acquisition order. The public entry below is the only
// coordinator; callers do not need to duplicate rollback for individual stages.
bool InitializeProcessIdentity(std::string* failure) {
  // Platform stores borrowed pointers. Set them once, before VM/IO threads or
  // child isolates can read them; these buffers live until process exit.
  if (resolved_executable.empty()) {
    // GetResolvedExecutableName's lazy path uses Dart_ScopeAllocate, which is
    // unavailable before VM/isolate startup. Resolve into host memory instead.
    char path[PATH_MAX + 1];
    const auto size =
        dart::bin::Platform::ResolveExecutablePathInto(path, sizeof(path));
    if (size < 0 || static_cast<size_t>(size) >= sizeof(path)) {
      *failure = "Unable to resolve executable path before VM initialization";
      return false;
    }
    resolved_executable.assign(path, size);
  }
  dart::bin::Platform::SetResolvedExecutableName(resolved_executable.c_str());
  if (!executable_name.empty()) {
    dart::bin::Platform::SetExecutableName(executable_name.c_str());
  }
  if (dart::bin::Platform::GetExecutableName() == nullptr) {
    dart::bin::Platform::SetExecutableName(resolved_executable.c_str());
  }
  executable_argv.push_back(nullptr);  // executable itself is not an argument
  for (auto& argument : executable_arguments) {
    executable_argv.push_back(argument.data());
  }
  dart::bin::Platform::SetExecutableArguments(executable_argv.size(),
                                              executable_argv.data());
  return true;
}

bool InitializeIO(std::string* failure) {
  dart::bin::Socket::set_short_socket_read(runtime_options_flags &
                                           DM_RUNTIME_SHORT_SOCKET_READ);
  dart::bin::Socket::set_short_socket_write(runtime_options_flags &
                                            DM_RUNTIME_SHORT_SOCKET_WRITE);
  dart::bin::SSLCertContext::set_root_certs_file(
      root_certs_file.empty() ? nullptr : root_certs_file.c_str());
  dart::bin::SSLCertContext::set_root_certs_cache(
      root_certs_cache.empty() ? nullptr : root_certs_cache.c_str());
  dart::bin::SSLCertContext::set_long_ssl_cert_evaluation(
      runtime_options_flags & DM_RUNTIME_LONG_SSL_EVALUATION);
  dart::bin::SSLCertContext::set_bypass_trusting_system_roots(
      runtime_options_flags & DM_RUNTIME_BYPASS_SYSTEM_ROOTS);
  dart::bin::FileSystemWatcher::set_delayed_filewatch_callback(
      runtime_options_flags & DM_RUNTIME_DELAYED_FILEWATCH);
  if (runtime_options_flags & DM_RUNTIME_DETERMINISTIC) {
    dart::bin::IOService::set_max_concurrency(1);
  }
  if (runtime_options_flags & DM_RUNTIME_SUPPRESS_CORE_DUMP) {
    dart::bin::Platform::SetCoreDumpResourceLimit(0);
  }
  char* error = nullptr;
  if (!dart::embedder::InitOnce(&error)) {
    *failure = error ? error : "Embedder initialization failed";
    std::free(error);
    return false;
  }
  initialization_stage = InitializationStage::io_ready;
  if (!cleanup_directory.empty() || !exit_depfile.empty()) {
    dart::bin::Process::SetExitHook(HardExitActions);
  }
  return true;
}

char* SetVMFlags() {
  std::vector<const char*> flags = {"--precompilation"};
#ifndef PRODUCT
  flags.push_back("--profiler");
#endif
  for (const auto& flag : runtime_flags) {
    flags.push_back(flag.c_str());
  }
  if (runtime_options_flags & DM_RUNTIME_DETERMINISTIC) {
    flags.push_back("--deterministic");
  }
#ifndef PRODUCT
  if (profile_microtasks) {
    flags.push_back("--profile_microtasks");
  }
#endif
  return Dart_SetVMFlags(flags.size(), flags.data());
}

char* InitializeVM(const uint8_t* data, const uint8_t* text) {
#ifndef PRODUCT
  service_data = data;
  service_text = text;
#else
  (void)data;
  (void)text;
#endif
  Dart_InitializeParams params{};
  params.version = DART_INITIALIZE_PARAMS_CURRENT_VERSION;
  params.entropy_source = dart::bin::DartUtils::EntropySource;
  params.file_open = dart::bin::OpenFile;
  params.file_read = dart::bin::ReadFile;
  params.file_write = dart::bin::WriteFile;
  params.file_close = dart::bin::CloseFile;
#ifndef PRODUCT
  if (service_enabled) {
    params.create_group = CreateGroup;
  }
#else
  params.create_group = CreateGroup;
#endif
  params.initialize_isolate = InitializeChild;
  params.shutdown_isolate = ShutdownChild;
  params.cleanup_isolate = CleanupChild;
  params.cleanup_group = CleanupGroup;
  return Dart_Initialize(&params);
}

bool RollbackInitialization(char* error, std::string* failure) {
  *failure = error;
  std::free(error);
  std::string cleanup_failure;
  if (!CleanupVMAndIO(&cleanup_failure)) {
    *failure += "; rollback: " + cleanup_failure;
  }
  return false;
}

bool InitializeVMCallbacks(std::string* failure) {
#ifdef PRODUCT
  (void)failure;
#else
  char* error = Dart_SetServiceStreamCallbacks(ListenStream, CancelStream);
  if (error) {
    return RollbackInitialization(error, failure);
  }
  Dart_SetEmbedderInformationCallback(EmbedderInformation);
#endif
  return true;
}

}  // namespace

bool Initialize(std::string* failure, const uint8_t* data,
                const uint8_t* text) {
  if (!InitializeProcessSignals(failure) || !InitializeICU(failure) ||
      !InitializeProcessIdentity(failure)) {
    return false;
  }
  if (!InitializeIO(failure)) {
    return false;
  }
  char* error = SetVMFlags();
  if (!error) {
    error = InitializeVM(data, text);
  }
  if (error) {
    return RollbackInitialization(error, failure);
  }
  initialization_stage = InitializationStage::vm_ready;
  return InitializeVMCallbacks(failure);
}

Dart_Handle SetupCoreLibraries(bool allow_exit, const char* script,
                               const char* packages) {
  dart::bin::DartIoSettings io;
  io.disable_exit =
      !allow_exit || (runtime_options_flags & DM_RUNTIME_DISABLE_EXIT);
  io.enable_network_profiling = network_profiling;
  io.script_uri = script_override.empty() ? script : script_override.c_str();
  if (!namespace_root.empty()) {
    io.namespace_root = Dart_NewStringFromCString(namespace_root.c_str());
  }
  if (!packages_override.empty()) {
    packages = packages_override.c_str();
  }
  auto result = dart::bin::DartUtils::SetupCoreLibraries(
      false, runtime_options_flags & DM_RUNTIME_TRACE_LOADING,
      profile_microtasks, io);
  if (Dart_IsError(result)) {
    return result;
  }
  auto config = dart::bin::DartUtils::SetupPackageConfig(
      packages && *packages ? packages : nullptr);
  if (Dart_IsError(config)) {
    return config;
  }
  // The official snapshot loader separately initializes runtime package URI
  // resolution. Static AOT has no loader object, but needs the same builtin
  // hook.
  Dart_Handle args[] = {
      config,
      Dart_NewStringFromCString(
          dart::bin::DartUtils::original_working_directory),
      io.script_uri ? Dart_NewStringFromCString(io.script_uri) : Dart_Null()};
  return Dart_Invoke(dart::bin::DartUtils::LookupBuiltinLib(),
                     Dart_NewStringFromCString("_Init"), 3, args);
}

Dart_Handle StartMain(Dart_Handle arguments) {
  auto entry =
      Dart_GetField(Dart_RootLibrary(), Dart_NewStringFromCString("main"));
  if (Dart_IsError(entry)) {
    return entry;
  }
  auto library = Dart_LookupLibrary(Dart_NewStringFromCString("dart:isolate"));
  if (Dart_IsError(library)) {
    return library;
  }
  Dart_Handle args[] = {entry, arguments};
  return Dart_Invoke(library, Dart_NewStringFromCString("_startMainIsolate"), 2,
                     args);
}

int64_t ExitCode() {
  return dart::bin::Process::GlobalExitCode();
}

Dart_Handle DrainMicrotasks(Dart_Handle library, Dart_Handle name) {
  return Dart_Invoke(library, name, 0, nullptr);
}

const char* DrainFunctionName() {
  return "_runPendingImmediateCallback";
}

}  // namespace dm::dart_adapter

#include "dart_adapter.h"

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <mutex>
#include <unordered_set>

#include "dm_api.h"

namespace dm::dart_adapter {

struct GroupState {
  std::mutex lock;
  bool closing = false, allow_exit;
  size_t pending_cleanup = 0;
  std::string script, packages, failure;
  DM_IsolateGroupContext* context = nullptr;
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
uint32_t runtime_options_flags = 0;
bool network_profiling = false, profile_microtasks = false;
bool vm_initialized = false;
DM_VMDisposition disposition = DM_VM_NEVER_INITIALIZED;
#ifndef PRODUCT
bool service_enabled = false;
uint16_t service_port = 0;
std::string service_address = "127.0.0.1", service_info_file;
uint32_t service_flags = 0;
const uint8_t* service_data = nullptr;
const uint8_t* service_text = nullptr;
#endif

bool ConsumeError(char* error, std::string* failure) {
  if (!error) {
    return true;
  }
  *failure = error;
  std::free(error);
  return false;
}

bool ExitActions(int64_t code, std::string* failure, bool hard_exit = false) {
  if (!cleanup_directory.empty()) {
    std::error_code error;
    std::filesystem::remove_all(cleanup_directory, error);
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

void HardExitActions(int64_t code, void*) {
  std::string failure;
  if (!ExitActions(code, &failure, true)) {
    std::fprintf(stderr, "%s\n", failure.c_str());
    std::_Exit(255);
  }
}

struct IsolateData {
  std::shared_ptr<GroupState> group;
  DM_IsolateContext* context = nullptr;
  bool root;
};

using GroupData = std::shared_ptr<GroupState>;

DM_IsolateOptions IsolateOptions(bool allow_exit, DM_IsolateRole role) {
  DM_IsolateOptions options{};
  options.struct_size = sizeof(options);
  options.api_major = DM_API_VERSION_MAJOR;
  options.role = role;
  if (allow_exit && !(runtime_options_flags & DM_RUNTIME_DISABLE_EXIT)) {
    options.flags |= DM_ISOLATE_ALLOW_EXIT;
  }
  if (runtime_options_flags & DM_RUNTIME_TRACE_LOADING) {
    options.flags |= DM_ISOLATE_TRACE_LOADING;
  }
  if (network_profiling) {
    options.flags |= DM_ISOLATE_NETWORK_PROFILING;
  }
  if (profile_microtasks) {
    options.flags |= DM_ISOLATE_MICROTASK_PROFILING;
  }
  options.namespace_root =
      namespace_root.empty() ? nullptr : namespace_root.c_str();
  return options;
}

void ShutdownChild(void*, void* data) {
  auto* isolate = static_cast<IsolateData*>(data);
  if (!isolate) {
    return;
  }
  DM_OnIsolateShutdown(isolate->context);
  if (!isolate->root) {
    std::lock_guard<std::mutex> guard(isolate->group->lock);
    isolate->group->children.erase(Dart_CurrentIsolate());
  }
}

void CleanupChild(void*, void* data) {
  auto* child = static_cast<IsolateData*>(data);
  if (!child) {
    return;
  }
  auto group = child->group;
  DM_OnIsolateCleanup(child->context);
  bool wake = false;
  if (!child->root) {
    std::lock_guard<std::mutex> guard(group->lock);
    --group->pending_cleanup;
    wake = group->closing && !group->pending_cleanup;
  }
  delete child;
  if (wake && group->wake) {
    group->wake();
  }
}

void CleanupGroup(void* data) {
  auto* handle = static_cast<GroupData*>(data);
  if (!handle) {
    return;
  }
  char* error = DM_OnIsolateGroupCleanup((*handle)->context);
  if (error) {
    std::fprintf(stderr, "DM session group cleanup: %s\n", error);
    std::free(error);
    std::abort();
  }
  (*handle)->context = nullptr;
  delete handle;
}

bool InitializeChild(void** child_data, char** error) {
  *child_data = nullptr;
  auto* handle = static_cast<GroupData*>(Dart_CurrentIsolateGroupData());
  if (!handle) {
    *error = strdup("No business session for this isolate");
    return false;
  }
  auto group = *handle;
  auto* child = new IsolateData{group, nullptr, false};
  {
    std::lock_guard<std::mutex> guard(group->lock);
    if (group->closing) {
      delete child;
      *error = strdup("Session is closing");
      return false;
    }
    group->children.insert(Dart_CurrentIsolate());
    ++group->pending_cleanup;
  }
  auto options = IsolateOptions(group->allow_exit, DM_ISOLATE_APPLICATION);
  *error = DM_CreateIsolateContext(group->context, &options, &child->context);
  if (!*error) {
    Dart_EnterScope();
    auto result = DM_InitializeIsolate(child->context, nullptr);
    if (Dart_IsError(result)) {
      *error = strdup(Dart_GetError(result));
    }
    Dart_ExitScope();
  }
  if (*error) {
    // RunLightweight installs callback data only on true, and owns shutdown
    // after false. Release our unpublished context while the isolate lives.
    DM_AbortIsolateInitialization(child->context);
    std::lock_guard<std::mutex> guard(group->lock);
    group->children.erase(Dart_CurrentIsolate());
    --group->pending_cleanup;
    delete child;
    return false;
  }
  *child_data = child;
  return true;
}

Dart_Isolate CreateGroup(const char* uri, const char* main, const char*,
                         const char*, Dart_IsolateFlags* flags, void*,
                         char** error) {
#ifndef PRODUCT
  if (uri && !std::strcmp(uri, DART_VM_SERVICE_ISOLATE_NAME)) {
    auto group = std::make_shared<GroupState>();
    group->allow_exit = false;
    group->script = uri;
    DM_IsolateGroupOptions group_options{};
    group_options.struct_size = sizeof(group_options);
    group_options.api_major = DM_API_VERSION_MAJOR;
    group_options.script_uri = uri;
    *error = DM_CreateIsolateGroupContext(&group_options, &group->context);
    if (*error) {
      return nullptr;
    }
    auto* handle = new GroupData(group);
    auto* child = new IsolateData{group, nullptr, true};
    auto isolate_options = IsolateOptions(false, DM_ISOLATE_VM_SERVICE);
    *error = DM_CreateIsolateContext(group->context, &isolate_options,
                                     &child->context);
    if (*error) {
      delete child;
      CleanupGroup(handle);
      return nullptr;
    }
    DM_IsolateCreationData creation{};
    creation.struct_size = sizeof(creation);
    creation.api_major = DM_API_VERSION_MAJOR;
    creation.context = child->context;
    creation.script_uri = uri;
    creation.debug_name = main;
    creation.flags = flags;
    creation.isolate_group_data = handle;
    creation.isolate_data = child;
    DM_VMServiceOptions options{};
    options.struct_size = sizeof(options);
    options.api_major = DM_API_VERSION_MAJOR;
    options.address = service_address.c_str();
    options.port =
        (service_flags & DM_SERVICE_NO_AUTOSTART) ? -1 : service_port;
    options.info_file =
        service_info_file.empty() ? nullptr : service_info_file.c_str();
    if (service_flags & DM_SERVICE_DISABLE_AUTH) {
      options.flags |= DM_VM_SERVICE_DISABLE_AUTH;
    }
    if (service_flags & DM_SERVICE_DISABLE_ORIGIN_CHECK) {
      options.flags |= DM_VM_SERVICE_DISABLE_ORIGIN_CHECK;
    }
    if (service_flags & DM_SERVICE_DETERMINISTIC) {
      options.flags |= DM_VM_SERVICE_DETERMINISTIC;
    }
    if (service_flags & DM_SERVICE_PORT_FALLBACK) {
      options.flags |= DM_VM_SERVICE_PORT_FALLBACK;
    }
    DM_IsolateCreationResult result{};
    *error = DM_CreateVMServiceIsolate(&creation, &options, service_data,
                                       service_text, &result);
    if (*error && !result.callback_data_transferred) {
      CleanupChild(nullptr, child);
      CleanupGroup(handle);
    }
    return result.isolate;
  }
#else
  (void)uri;
  (void)main;
  (void)flags;
#endif
  *error = strdup("Loading another unmanaged AOT program is not supported");
  return nullptr;
}

bool CleanupVMAndIO(std::string* failure) {
  if (vm_initialized) {
    char* error = Dart_Cleanup();
    vm_initialized = false;
    disposition = error ? DM_VM_CLEANUP_FAILED : DM_VM_CLEANUP_SUCCEEDED;
    if (error) {
      return ConsumeError(error, failure);
    }
  }
  return ConsumeError(DM_CleanupEmbedder(disposition), failure);
}

}  // namespace

std::shared_ptr<GroupState> NewGroup(bool allow_exit, std::string script,
                                     std::string packages,
                                     std::function<void()> wake) {
  auto group = std::make_shared<GroupState>();
  group->allow_exit = allow_exit;
  group->script = script_override.empty() ? std::move(script) : script_override;
  group->packages =
      packages_override.empty() ? std::move(packages) : packages_override;
  group->wake = std::move(wake);
  DM_IsolateGroupOptions options{};
  options.struct_size = sizeof(options);
  options.api_major = DM_API_VERSION_MAJOR;
  options.script_uri = group->script.c_str();
  options.package_config_uri =
      group->packages.empty() ? nullptr : group->packages.c_str();
  ConsumeError(DM_CreateIsolateGroupContext(&options, &group->context),
               &group->failure);
  return group;
}

Dart_Isolate CreateRoot(const std::shared_ptr<GroupState>& group,
                        const uint8_t* data, const uint8_t* text,
                        Dart_IsolateFlags* flags, char** error) {
  if (!group->context) {
    *error = strdup(group->failure.c_str());
    return nullptr;
  }
  auto* handle = new GroupData(group);
  auto* root = new IsolateData{group, nullptr, true};
  auto options = IsolateOptions(group->allow_exit, DM_ISOLATE_APPLICATION);
  *error = DM_CreateIsolateContext(group->context, &options, &root->context);
  if (*error) {
    delete root;
    CleanupGroup(handle);
    return nullptr;
  }
  flags->is_system_isolate = runtime_options_flags & DM_RUNTIME_SYSTEM_ISOLATE;
  auto isolate =
      Dart_CreateIsolateGroup(group->script.c_str(), "business", data, text,
                              flags, handle, root, error);
  if (!isolate) {
    // Locked VM has not transferred callback data on initial creation failure.
    CleanupChild(nullptr, root);
    CleanupGroup(handle);
    return nullptr;
  }
  *error = DM_SetupNativeAssets(group->context, nullptr);
  if (*error) {
    Dart_ShutdownIsolate();
    return nullptr;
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
  int64_t code = 0;
  char* error = DM_GetExitCode(&code);
  std::free(error);  // No IO on an already-rolled-back initialization.
  return CleanupVMAndIO(failure) && ExitActions(code, failure);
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
  if (!DM_HasCapability(DM_CAPABILITY_VM_SERVICE_AOT)) {
    return DM_NOT_SUPPORTED;
  }
  if (!required || (!buffer && capacity)) {
    return DM_INVALID_ARGUMENT;
  }
  size_t length = 0;
  char* error = DM_GetVMServiceUri(buffer, capacity, &length);
  *required = length;
  if (error) {
    std::free(error);
    return DM_INVALID_ARGUMENT;
  }
  return length ? DM_OK : DM_NOT_READY;
}

bool Initialize(std::string* failure, const uint8_t* data,
                const uint8_t* text) {
  DM_EmbedderOptions options{};
  options.struct_size = sizeof(options);
  options.api_major = DM_API_VERSION_MAJOR;
  options.executable =
      executable_name.empty() ? nullptr : executable_name.c_str();
  options.resolved_executable =
      resolved_executable.empty() ? nullptr : resolved_executable.c_str();
  options.root_certs_file =
      root_certs_file.empty() ? nullptr : root_certs_file.c_str();
  options.root_certs_cache =
      root_certs_cache.empty() ? nullptr : root_certs_cache.c_str();
  std::vector<const char*> args;
  for (const auto& arg : executable_arguments) {
    args.push_back(arg.c_str());
  }
  options.executable_arguments = args.data();
  options.executable_argument_count = args.size();
  if (runtime_options_flags & DM_RUNTIME_SHORT_SOCKET_READ) {
    options.flags |= DM_EMBEDDER_SHORT_SOCKET_READ;
  }
  if (runtime_options_flags & DM_RUNTIME_SHORT_SOCKET_WRITE) {
    options.flags |= DM_EMBEDDER_SHORT_SOCKET_WRITE;
  }
  if (runtime_options_flags & DM_RUNTIME_DELAYED_FILEWATCH) {
    options.flags |= DM_EMBEDDER_DELAYED_FILEWATCH;
  }
  if (runtime_options_flags & DM_RUNTIME_SUPPRESS_CORE_DUMP) {
    options.flags |= DM_EMBEDDER_SUPPRESS_CORE_DUMP;
  }
  if (runtime_options_flags & DM_RUNTIME_LONG_SSL_EVALUATION) {
    options.flags |= DM_EMBEDDER_LONG_SSL_EVALUATION;
  }
  if (runtime_options_flags & DM_RUNTIME_BYPASS_SYSTEM_ROOTS) {
    options.flags |= DM_EMBEDDER_BYPASS_SYSTEM_ROOTS;
  }
  if (runtime_options_flags & DM_RUNTIME_DETERMINISTIC) {
    options.max_io_concurrency = 1;
  }
  char* error = DM_InitializeEmbedder(&options);
  if (!error && (!cleanup_directory.empty() || !exit_depfile.empty())) {
    error = DM_SetExitHook(HardExitActions, nullptr);
  }
  std::vector<const char*> flags = {"--precompilation"};
#ifndef PRODUCT
  flags.push_back("--profiler");
  service_data = data;
  service_text = text;
#else
  (void)data;
  (void)text;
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
  if (!error) {
    error = Dart_SetVMFlags(flags.size(), flags.data());
  }
  Dart_InitializeParams params{};
  params.initialize_isolate = InitializeChild;
  params.shutdown_isolate = ShutdownChild;
  params.cleanup_isolate = CleanupChild;
  params.cleanup_group = CleanupGroup;
#ifndef PRODUCT
  if (service_enabled) {
    params.create_group = CreateGroup;
  }
#else
  params.create_group = CreateGroup;
#endif
  if (!error) {
    error = DM_ApplyVMDefaults(&params);
  }
  if (!error) {
    error = Dart_Initialize(&params);
    disposition = error ? DM_VM_INITIALIZATION_FAILED : DM_VM_CLEANUP_SUCCEEDED;
    vm_initialized = !error;
  }
#ifndef PRODUCT
  if (!error) {
    DM_VMHookOptions hooks{};
    hooks.struct_size = sizeof(hooks);
    hooks.api_major = DM_API_VERSION_MAJOR;
    hooks.hooks = DM_VM_HOOK_SERVICE_STREAMS | DM_VM_HOOK_EMBEDDER_INFORMATION;
    error = DM_InitializeVMHooks(&hooks);
  }
#endif
  if (!error) {
    return true;
  }
  ConsumeError(error, failure);
  std::string rollback;
  if (!CleanupVMAndIO(&rollback)) {
    *failure += "; rollback: " + rollback;
  }
  return false;
}

Dart_Handle SetupCoreLibraries(bool, const char*, const char*) {
  auto* data = static_cast<IsolateData*>(Dart_CurrentIsolateData());
  return DM_InitializeIsolate(data ? data->context : nullptr, nullptr);
}

Dart_Handle StartMain(Dart_Handle arguments) {
  auto* data = static_cast<IsolateData*>(Dart_CurrentIsolateData());
  return DM_StartMain(data ? data->context : nullptr, arguments);
}

int64_t ExitCode() {
  int64_t code = 0;
  char* error = DM_GetExitCode(&code);
  std::free(error);
  return code;
}

Dart_Handle DrainMicrotasks() {
  auto* data = static_cast<IsolateData*>(Dart_CurrentIsolateData());
  return DM_DrainMicrotasks(data ? data->context : nullptr);
}

}  // namespace dm::dart_adapter

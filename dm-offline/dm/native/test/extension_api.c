#define _POSIX_C_SOURCE 200809L
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "dm_api.h"

extern const uint8_t dm_test_data[] __asm__(kSnapshotDataAsmSymbol);
extern const uint8_t dm_test_text[] __asm__(kSnapshotTextAsmSymbol);

typedef struct {
  int magic;
  DM_IsolateGroupContext* dm;
} AppGroup;

typedef struct {
  int magic;
  DM_IsolateContext* dm;
} AppIsolate;

static atomic_int created, cleaned, groups_cleaned, aborted;
static int child_failure_stage;
static atomic_int checks;

#define CHECK(condition)                                              \
  do {                                                                \
    ++checks;                                                         \
    if (!(condition)) {                                               \
      fprintf(stderr, "Extension check failed at %d: %s\n", __LINE__, \
              #condition);                                            \
      abort();                                                        \
    }                                                                 \
  } while (0)

static void NativeOK(char* error) {
  if (error) {
    fprintf(stderr, "Native error: %s\n", error);
    free(error);
    abort();
  }
  ++checks;
}

static void NativeError(char* error) {
  CHECK(error != NULL && *error != 0);
  free(error);
}

static void DartOK(Dart_Handle result) {
  if (Dart_IsError(result)) {
    fprintf(stderr, "Dart error: %s\n", Dart_GetError(result));
    abort();
  }
  ++checks;
}

static void Shutdown(void* group_data, void* isolate_data) {
  AppGroup* group = group_data;
  AppIsolate* isolate = isolate_data;
  if (!isolate) {
    return;
  }
  CHECK(group && group->magic == 0x1234 && isolate->magic == 0x5678);
  CHECK(Dart_CurrentIsolateGroupData() == group);
  CHECK(Dart_CurrentIsolateData() == isolate);
  DM_OnIsolateShutdown(isolate->dm);
  DM_OnIsolateShutdown(isolate->dm);
}

static void Cleanup(void* group_data, void* isolate_data) {
  (void)group_data;
  AppIsolate* isolate = isolate_data;
  if (!isolate) {
    return;
  }
  DM_OnIsolateCleanup(isolate->dm);
  isolate->dm = NULL;
  free(isolate);
  atomic_fetch_add(&cleaned, 1);
}

static void GroupCleanup(void* group_data) {
  AppGroup* group = group_data;
  if (!group) {
    return;
  }
  NativeOK(DM_OnIsolateGroupCleanup(group->dm));
  free(group);
  atomic_fetch_add(&groups_cleaned, 1);
}

static bool InitializeChild(void** out_data, char** error) {
  *out_data = NULL;
  AppGroup* group = Dart_CurrentIsolateGroupData();
  CHECK(group && group->magic == 0x1234);
  AppIsolate* child = calloc(1, sizeof(*child));
  CHECK(child != NULL);
  child->magic = 0x5678;
  *error = DM_CreateIsolateContext(group->dm, NULL, &child->dm);
  if (*error) {
    free(child);
    return false;
  }
  Dart_EnterScope();
  Dart_Handle result = Dart_Null();
  if (child_failure_stage != 1) {
    result = DM_SetupCoreLibraries(child->dm, NULL);
    if (!Dart_IsError(result) && child_failure_stage != 2) {
      result = DM_SetupLibraryContext(child->dm);
    }
  }
  if (Dart_IsError(result)) {
    *error = strdup(Dart_GetError(result));
  } else if (child_failure_stage) {
    *error = strdup("injected child initialization failure");
  }
  if (*error) {
    DM_AbortIsolateInitialization(child->dm);
    atomic_fetch_add(&aborted, 1);
  }
  Dart_ExitScope();
  if (*error) {
    free(child);
    return false;
  }
  *out_data = child;
  atomic_fetch_add(&created, 1);
  return true;
}

static int64_t NativeFortyTwo(void) {
  return 42;
}

static bool ContainsAsset(const char* id) {
  return !strcmp(id, "dm:test");
}

static int asset_handle;

static void* OpenAsset(const char* id, char** error) {
  *error = NULL;
  CHECK(ContainsAsset(id));
  return &asset_handle;
}

static char* AvailableAssets(void) {
  return strdup("dm:test");
}

static void* LookupAsset(void* handle, const char* symbol, char** error) {
  *error = NULL;
  CHECK(handle == &asset_handle);
  CHECK(!strcmp(symbol, "nativeFortyTwo"));

  union {
    int64_t (*function)(void);
    void* address;
  } cast;

  cast.function = NativeFortyTwo;
  return cast.address;
}

static void CloseAsset(void* handle, char** error) {
  *error = NULL;
  CHECK(handle == &asset_handle);
}

static bool CustomEntropy(uint8_t* buffer, intptr_t size) {
  (void)buffer;
  (void)size;
  return false;
}

static void CheckNativeAPI(void) {
  DM_ApiVersion version = DM_GetApiVersion();
  CHECK(version.major == 1 && version.minor == 0);
  CHECK(DM_HasCapability(DM_CAPABILITY_AOT | DM_CAPABILITY_NATIVE_ASSETS));
  CHECK(!DM_HasCapability(0));
  CHECK(!DM_HasCapability(UINT64_C(1) << 63));
  CHECK(!DM_HasCapability(DM_CAPABILITY_JIT | DM_CAPABILITY_KERNEL_SERVICE));
  DM_BuildInfo info = {0};
  NativeError(DM_GetBuildInfo(&info));
  info.struct_size = sizeof(info);
  info.api_major = DM_API_VERSION_MAJOR;
  NativeOK(DM_GetBuildInfo(&info));
  CHECK(info.dart_version && info.dart_revision && info.runtime_build_id);
  CHECK(strlen(info.public_headers_id) == 64);
  CHECK(info.target_abi && info.build_mode);
  int64_t code = -1;
  NativeError(DM_GetExitCode(&code));
  CHECK(code == 0);
  NativeError(DM_SetCaptureStdout(true));
  CHECK(!DM_ServiceStreamListen("unknown"));
  DM_ServiceStreamCancel(NULL);

  DM_NativeLibraryOptions library_options = {0};
  library_options.struct_size = sizeof(library_options);
  library_options.api_major = DM_API_VERSION_MAJOR;
  library_options.kind = DM_NATIVE_LIBRARY_PROCESS;
  DM_NativeLibrary* library = NULL;
  NativeOK(DM_OpenNativeLibrary(&library_options, &library));
  CHECK(library != NULL);
  void* address = NULL;
  NativeOK(DM_LookupNativeSymbol(library, "malloc", &address));
  CHECK(address != NULL);
  NativeError(
      DM_LookupNativeSymbol(library, "dm_missing_symbol_738193", &address));
  CHECK(address == NULL);
  NativeOK(DM_CloseNativeLibrary(library));
  NativeError(DM_CloseNativeLibrary(NULL));
  library_options.kind = DM_NATIVE_LIBRARY_ABSOLUTE;
  library_options.path = "relative";
  NativeError(DM_OpenNativeLibrary(&library_options, &library));
  CHECK(library == NULL);

  Dart_InitializeParams params = {0}, previous;
  params.file_open = DM_OpenFile;
  previous = params;
  NativeError(DM_ApplyVMDefaults(&params));
  CHECK(memcmp(&params, &previous, sizeof(params)) == 0);
  params.file_read = DM_ReadFile;
  params.file_write = DM_WriteFile;
  params.file_close = DM_CloseFile;
  params.entropy_source = CustomEntropy;
  NativeOK(DM_ApplyVMDefaults(&params));
  CHECK(params.file_open == DM_OpenFile &&
        params.entropy_source == CustomEntropy);
  CHECK(params.version == DART_INITIALIZE_PARAMS_CURRENT_VERSION);

  DM_IsolateCreationResult result;
  result.isolate = (Dart_Isolate)(uintptr_t)1;
  result.callback_data_transferred = true;
  NativeError(DM_CreateKernelServiceIsolate(NULL, NULL, 0, &result));
  CHECK(result.isolate == NULL && !result.callback_data_transferred);
  result.callback_data_transferred = true;
  NativeError(
      DM_CreateVMServiceIsolateFromKernel(NULL, NULL, NULL, 0, &result));
  CHECK(result.isolate == NULL && !result.callback_data_transferred);
  NativeError(DM_CreateVMServiceIsolate(NULL, NULL, NULL, NULL, &result));
  CHECK(result.isolate == NULL && !result.callback_data_transferred);
}

#ifndef DM_EXTENSION_TEST_ENTRY
#define DM_EXTENSION_TEST_ENTRY main
#endif
int DM_EXTENSION_TEST_ENTRY(int argc, char** argv) {
  child_failure_stage = argc > 1 ? atoi(argv[1]) : 0;
  const int assets_mode = argc > 2 ? atoi(argv[2]) : 0;
  CheckNativeAPI();
  DM_EmbedderOptions options = {0};
  options.struct_size = sizeof(options);
  options.api_major = DM_API_VERSION_MAJOR;
  options.flags = UINT64_C(1) << 63;
  NativeError(DM_InitializeEmbedder(&options));
  options.flags = 0;
  options.executable = "dm-extension-host";
  options.resolved_executable = "/dm/extension/resolved";
  const char* executable_args[] = {"--dm-extension-test"};
  options.executable_arguments = executable_args;
  options.executable_argument_count = 1;
  NativeOK(DM_InitializeEmbedder(&options));
  NativeError(DM_InitializeEmbedder(NULL));
  NativeOK(DM_SetExitHook(NULL, NULL));
  NativeOK(DM_SetCaptureStdout(false));
  NativeOK(DM_SetCaptureStderr(false));
  CHECK(DM_ServiceStreamListen("Stdout"));
  DM_ServiceStreamCancel("Stdout");
  uint8_t entropy[32];
  CHECK(DM_GetEntropy(entropy, sizeof(entropy)));
  CHECK(DM_GetEntropy(NULL, 0));
  CHECK(!DM_GetEntropy(NULL, 1));
  CHECK(!DM_GetEntropy(entropy, -1));
  if (DM_HasCapability(DM_CAPABILITY_VM_SERVICE_AOT)) {
    size_t required = 100;
    NativeOK(DM_GetVMServiceUri(NULL, 0, &required));
    CHECK(required == 0);
  }

  AppGroup* group = calloc(1, sizeof(*group));
  AppIsolate* root = calloc(1, sizeof(*root));
  CHECK(group && root);
  group->magic = 0x1234;
  root->magic = 0x5678;
  DM_IsolateGroupOptions group_options = {0};
  group_options.struct_size = sizeof(group_options);
  group_options.api_major = DM_API_VERSION_MAJOR;
  group_options.script_uri = "file:///dm/space%20and%23hash/entry";
  NativeOK(DM_CreateIsolateGroupContext(&group_options, &group->dm));
  NativeOK(DM_CreateIsolateContext(group->dm, NULL, &root->dm));
  NativeError(DM_OnIsolateGroupCleanup(group->dm));
  NativeError(DM_CleanupEmbedder(DM_VM_NEVER_INITIALIZED));

  Dart_InitializeParams params = {0};
  params.initialize_isolate = InitializeChild;
  params.shutdown_isolate = Shutdown;
  params.cleanup_isolate = Cleanup;
  params.cleanup_group = GroupCleanup;
  NativeOK(DM_ApplyVMDefaults(&params));
  CHECK(params.initialize_isolate == InitializeChild &&
        params.cleanup_group == GroupCleanup);
  const char* flags[] = {"--precompilation"};
  NativeOK(Dart_SetVMFlags(1, flags));
  NativeOK(Dart_Initialize(&params));
  DM_VMHookOptions hooks = {0};
  hooks.struct_size = sizeof(hooks);
  hooks.api_major = DM_API_VERSION_MAJOR;
  if (DM_HasCapability(DM_CAPABILITY_VM_SERVICE_AOT)) {
    hooks.hooks = DM_VM_HOOK_SERVICE_STREAMS | DM_VM_HOOK_EMBEDDER_INFORMATION;
    hooks.embedder_name = "dm-extension-verification";
  }
  if (hooks.hooks) {
    NativeOK(Dart_SetServiceStreamCallbacks(DM_ServiceStreamListen,
                                            DM_ServiceStreamCancel));
    NativeError(DM_InitializeVMHooks(&hooks));
    NativeOK(Dart_SetServiceStreamCallbacks(NULL, NULL));
  }
  NativeOK(DM_InitializeVMHooks(&hooks));
  NativeError(DM_InitializeVMHooks(&hooks));
  Dart_IsolateFlags isolate_flags;
  Dart_IsolateFlagsInitialize(&isolate_flags);
  char* error = NULL;
  Dart_Isolate isolate = Dart_CreateIsolateGroup(
      group_options.script_uri, "extension-test", dm_test_data, dm_test_text,
      &isolate_flags, group, root, &error);
  if (!isolate) {
    fprintf(stderr, "Creation: %s\n", error);
    free(error);
    return 1;
  }
  atomic_fetch_add(&created, 1);
  Dart_EnterScope();
  CHECK(Dart_IsApiError(DM_InitializeIsolate(root->dm, NULL)));
  Dart_ExitScope();
  NativeAssetsApi assets = {0};
  assets.contains_asset = ContainsAsset;
  assets.dlopen_asset = OpenAsset;
  assets.available_assets = AvailableAssets;
  assets.dlsym = LookupAsset;
  assets.dlclose = CloseAsset;
  DM_NativeAssetsOptions assets_options = {0};
  assets_options.struct_size = sizeof(assets_options);
  assets_options.api_major = DM_API_VERSION_MAJOR;
  assets_options.mode = DM_NATIVE_ASSETS_CUSTOM;
  assets_options.callbacks = &assets;
  if (assets_mode == 2) {
    Dart_InitializeNativeAssetsResolver(&assets);
    assets_options.mode = DM_NATIVE_ASSETS_HOST_INSTALLED;
    assets_options.callbacks = NULL;
  }
  NativeOK(
      DM_SetupNativeAssets(group->dm, assets_mode ? &assets_options : NULL));
  NativeError(DM_SetupNativeAssets(group->dm, NULL));
  Dart_EnterScope();
  DM_LibraryHooks invalid_hooks = {0};
  CHECK(Dart_IsApiError(DM_InitializeIsolate(root->dm, &invalid_hooks)));
  DM_LibraryHooks default_hooks = {0};
  default_hooks.struct_size = sizeof(default_hooks);
  default_hooks.api_major = DM_API_VERSION_MAJOR;
  default_hooks.http_connection_hook = Dart_Null();
  default_hooks.locale_name_callback = Dart_Null();
  DartOK(DM_SetupCoreLibraries(root->dm, &default_hooks));
  CHECK(Dart_IsApiError(DM_InitializeIsolate(root->dm, NULL)));
  DartOK(DM_SetupLibraryContext(root->dm));
  CHECK(Dart_IsApiError(DM_SetupLibraryContext(root->dm)));
  Dart_Handle thrown = Dart_Invoke(
      Dart_RootLibrary(), Dart_NewStringFromCString("throwForHost"), 0, NULL);
  CHECK(Dart_IsUnhandledExceptionError(thrown));
  CHECK(Dart_ErrorHasException(thrown));
  CHECK(!Dart_IsNull(Dart_ErrorGetStackTrace(thrown)));
  CHECK(strstr(Dart_GetError(thrown), "original exception preserved") != NULL);
  Dart_Handle core = Dart_LookupLibrary(Dart_NewStringFromCString("dart:core"));
  DartOK(core);
  Dart_Handle string_type = Dart_GetNonNullableType(
      core, Dart_NewStringFromCString("String"), 0, NULL);
  DartOK(string_type);
  Dart_Handle arguments =
      Dart_NewListOfTypeFilled(string_type, Dart_NewStringFromCString(""), 1);
  DartOK(arguments);
  DartOK(Dart_ListSetAt(
      arguments, 0,
      Dart_NewStringFromCString(child_failure_stage
                                    ? "spawn-fails"
                                    : (assets_mode ? "all-native" : "all"))));
  DartOK(DM_StartMain(root->dm, arguments));
  CHECK(Dart_IsApiError(DM_StartMain(root->dm, arguments)));
  DartOK(DM_DrainMicrotasks(root->dm));
  Dart_ExitScope();
  Dart_ExitIsolate();
  NativeOK(Dart_IsolateMakeRunnable(isolate));
  Dart_EnterIsolate(isolate);
  Dart_EnterScope();
  DartOK(Dart_RunLoop());
  Dart_ExitScope();
  Dart_ShutdownIsolate();
  int64_t code;
  NativeOK(DM_GetExitCode(&code));
  CHECK(code == 0);
  NativeOK(Dart_Cleanup());
  CHECK(atomic_load(&created) == atomic_load(&cleaned));
  CHECK(atomic_load(&groups_cleaned) == 1);
  CHECK((child_failure_stage != 0) == (atomic_load(&aborted) > 0));
  NativeOK(DM_CleanupEmbedder(DM_VM_CLEANUP_SUCCEEDED));
  NativeOK(DM_CleanupEmbedder(DM_VM_CLEANUP_SUCCEEDED));
  NativeError(DM_GetExitCode(&code));
  NativeError(DM_SetCaptureStderr(true));
  NativeError(DM_InitializeEmbedder(NULL));
  NativeOK(DM_GetBuildInfo(&(DM_BuildInfo){.struct_size = sizeof(DM_BuildInfo),
                                           .api_major = DM_API_VERSION_MAJOR}));
  printf("DM_EXTENSION_OK checks=%d created=%d cleaned=%d aborted=%d\n", checks,
         atomic_load(&created), atomic_load(&cleaned), atomic_load(&aborted));
  return 0;
}

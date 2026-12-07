/*
 * DM embedder extension API v1. Use alongside the matching Dart public headers.
 * Error ownership and isolate/scope requirements follow the Dart API.
 * See docs/DM-EXTENSION-API-DESIGN.md in the source distribution.
 */
#ifndef DM_API_H_
#define DM_API_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "dart_api.h"
#include "dart_tools_api.h"

#ifdef __cplusplus
extern "C" {
#endif

#define DM_API_VERSION_MAJOR 1u
#define DM_API_VERSION_MINOR 0u

/* Capabilities describe this build, not its current running state. */
#define DM_CAPABILITY_AOT UINT64_C(0x0001)
#define DM_CAPABILITY_JIT UINT64_C(0x0002)
#define DM_CAPABILITY_VM_SERVICE_AOT UINT64_C(0x0004)
#define DM_CAPABILITY_VM_SERVICE_KERNEL UINT64_C(0x0008)
#define DM_CAPABILITY_KERNEL_SERVICE UINT64_C(0x0010)
#define DM_CAPABILITY_NATIVE_ASSETS UINT64_C(0x0020)
#define DM_CAPABILITY_FILESYSTEM_NAMESPACE UINT64_C(0x0040)
#define DM_CAPABILITY_NETWORK_PROFILING UINT64_C(0x0080)
#define DM_CAPABILITY_MICROTASK_PROFILING UINT64_C(0x0100)

typedef struct {
  uint32_t major;
  uint32_t minor;
} DM_ApiVersion;

typedef struct {
  size_t struct_size;
  uint32_t api_major;
  const char* dart_version;
  const char* dart_revision;
  const char* runtime_build_id;
  const char* public_headers_id;
  const char* target_abi;
  const char* build_mode;
  uint64_t capabilities;
} DM_BuildInfo;

/* Error handling follows the public Dart API conventions:
 * - Native char* calls: NULL means success; otherwise the caller free()s the
 *   malloc-allocated diagnostic, as with Dart_Initialize/Dart_Cleanup.
 * - Dart_Handle calls: current isolate + scope required; Dart_Null() means
 *   success, Dart_IsError() detects failure, Dart_GetError() borrows scope
 * text.
 * - Callback-compatible calls retain the exact upstream return convention.
 * No DM status codes, last-error state, or separate error allocator. */
DM_ApiVersion DM_GetApiVersion(void);

/* out_info has an initialized struct_size/api_major prefix. Returned strings
 * are static, borrowed, and valid for the lifetime of the linked runtime. */
char* DM_GetBuildInfo(DM_BuildInfo* out_info);

/* All requested bits must be known and compiled in. Zero/unknown bits: false.
 */
bool DM_HasCapability(uint64_t capabilities);

typedef uint32_t DM_ICUMode;

enum { DM_ICU_BUNDLED = 0, DM_ICU_HOST_INITIALIZED = 1 };

typedef uint32_t DM_SignalPolicy;

enum { DM_SIGNALS_EMBEDDED = 0, DM_SIGNALS_HOST_MANAGED = 1 };

#define DM_EMBEDDER_SHORT_SOCKET_READ UINT64_C(0x0001)
#define DM_EMBEDDER_SHORT_SOCKET_WRITE UINT64_C(0x0002)
#define DM_EMBEDDER_DELAYED_FILEWATCH UINT64_C(0x0004)
#define DM_EMBEDDER_SUPPRESS_CORE_DUMP UINT64_C(0x0008)
#define DM_EMBEDDER_LONG_SSL_EVALUATION UINT64_C(0x0010)
#define DM_EMBEDDER_BYPASS_SYSTEM_ROOTS UINT64_C(0x0020)

typedef struct {
  size_t struct_size;
  uint32_t api_major;
  DM_ICUMode icu_mode;
  DM_SignalPolicy signal_policy;
  uint64_t flags;
  const char* executable;
  const char* resolved_executable;
  size_t executable_argument_count;
  const char* const* executable_arguments;
  const char* root_certs_file;
  const char* root_certs_cache;
  const char* system_temp_directory;
  uint32_t max_io_concurrency;
} DM_EmbedderOptions;

/* One process-global embedder for the process's single VM. Copies options and
 * strings. No Dart_Initialize, Dart_SetVMFlags, environment parsing or chdir.
 * NULL options selects bundled ICU and the embedded signal policy. */
char* DM_InitializeEmbedder(const DM_EmbedderOptions* options);

typedef void (*DM_ExitHook)(int64_t exit_code, void* user_data);

/* Optional process-global hook for an explicit Dart exit(). Register before
 * Dart_Initialize; NULL clears it. user_data is borrowed until embedder
 * cleanup. Runs synchronously on the exiting thread; cannot veto exit or run
 * Dart code. Normal Dart_Cleanup/DM_CleanupEmbedder do not invoke this hook. */
char* DM_SetExitHook(DM_ExitHook hook, void* user_data);

/* Before Dart_Initialize. Preserves non-NULL file/entropy callbacks. A
 * partially supplied file callback quartet is rejected; params is unchanged on
 * failure. Does not install/replace isolate, group, thread, or service
 * callbacks. */
char* DM_ApplyVMDefaults(Dart_InitializeParams* params);

#define DM_VM_HOOK_SERVICE_STREAMS UINT64_C(0x0001)
#define DM_VM_HOOK_EMBEDDER_INFORMATION UINT64_C(0x0002)

typedef struct {
  size_t struct_size;
  uint32_t api_major;
  uint64_t hooks;
  const char* embedder_name;
} DM_VMHookOptions;

/* After successful Dart_Initialize, outside an isolate. Registers only selected
 * hooks using Dart registration rules: an occupied service-stream slot causes
 * an error; the host must unregister its callbacks first. No automatic
 * chaining. hooks == 0 installs nothing. */
char* DM_InitializeVMHooks(const DM_VMHookOptions* options);

typedef uint32_t DM_VMDisposition;

enum {
  DM_VM_NEVER_INITIALIZED = 0,
  DM_VM_INITIALIZATION_FAILED = 1,
  DM_VM_CLEANUP_SUCCEEDED = 2,
  DM_VM_CLEANUP_FAILED = 3
};

/* Host assertion about the result of direct Dart API calls. Never calls
 * Dart_Cleanup itself. CLEANUP_FAILED leaves IO alive and returns
 * an error. All DM group/isolate contexts must first be released.
 * Successful cleanup is terminal and idempotent; initialization cannot recur.
 */
char* DM_CleanupEmbedder(DM_VMDisposition vm_disposition);

/* Default implementations matching the public Dart callback typedefs.
 * Valid from embedder-ready until cleanup; never mix streams from other
 * providers. ReadFile data is malloc-allocated and is freed with free(). */
void* DM_OpenFile(const char* name, bool write);

void DM_ReadFile(uint8_t** data, intptr_t* file_length, void* stream);

/* Upstream callback ABI cannot report a recoverable write/close error. */
void DM_WriteFile(const void* data, intptr_t length, void* stream);

void DM_CloseFile(void* stream);

bool DM_GetEntropy(uint8_t* buffer, intptr_t length);

typedef struct DM_IsolateGroupContext DM_IsolateGroupContext;
typedef struct DM_IsolateContext DM_IsolateContext;

typedef struct {
  size_t struct_size;
  uint32_t api_major;
  /* Absolute application URI, or one of Dart's two reserved service names. */
  const char* script_uri;
  const char* package_config_uri;
  const char* native_assets_base_file;
} DM_IsolateGroupOptions;

/* Native-only allocation, before or after VM initialization. Native strings
 * are copied; no VM group is created. Success returns one caller-owned context.
 * A context can bind to exactly one actual Dart isolate group. */
char* DM_CreateIsolateGroupContext(const DM_IsolateGroupOptions* options,
                                   DM_IsolateGroupContext** out_context);

typedef uint32_t DM_IsolateRole;

enum {
  DM_ISOLATE_APPLICATION = 0,
  DM_ISOLATE_VM_SERVICE = 1,
  DM_ISOLATE_KERNEL_SERVICE = 2
};

#define DM_ISOLATE_ALLOW_EXIT UINT64_C(0x0001)
#define DM_ISOLATE_TRACE_LOADING UINT64_C(0x0002)
#define DM_ISOLATE_NETWORK_PROFILING UINT64_C(0x0004)
#define DM_ISOLATE_MICROTASK_PROFILING UINT64_C(0x0008)

typedef struct {
  size_t struct_size;
  uint32_t api_major;
  DM_IsolateRole role;
  uint64_t flags;
  const char* namespace_root;
} DM_IsolateOptions;

/* Native-only allocation. Retains a reference to the group context; all
 * contexts must be released before OnIsolateGroupCleanup can succeed. */
char* DM_CreateIsolateContext(DM_IsolateGroupContext* group,
                              const DM_IsolateOptions* options,
                              DM_IsolateContext** out_context);

typedef uint32_t DM_NativeAssetsMode;

enum {
  DM_NATIVE_ASSETS_DEFAULT = 0,
  DM_NATIVE_ASSETS_CUSTOM = 1,
  DM_NATIVE_ASSETS_HOST_INSTALLED = 2
};

typedef struct {
  size_t struct_size;
  uint32_t api_major;
  DM_NativeAssetsMode mode;
  const NativeAssetsApi* callbacks;
} DM_NativeAssetsOptions;

/* Current newly-created group required; before ANY Dart execution or spawn.
 * NULL options uses DM defaults. CUSTOM copies the whole callback table, with
 * no automatic merging. HOST_INSTALLED records the host's prior installation.
 * Does not write Dart isolate_data or isolate_group_data. */
char* DM_SetupNativeAssets(DM_IsolateGroupContext* group,
                           const DM_NativeAssetsOptions* options);

typedef struct {
  size_t struct_size;
  uint32_t api_major;
  Dart_Handle http_connection_hook;
  Dart_Handle locale_name_callback;
} DM_LibraryHooks;

/* These Dart_Handle-returning calls require the context's current isolate and
 * an active scope. Success is Dart_Null(), failure is a Dart error handle.
 * NULL hooks or NULL hook fields choose defaults. Handles are borrowed only
 * during the call; installed Dart fields retain their referenced objects. */
/* Primitive stage 1: core/IO/async/isolate/builtin resolvers and hooks. */
Dart_Handle DM_SetupCoreLibraries(DM_IsolateContext* context,
                                  const DM_LibraryHooks* hooks);

/* Primitive stage 2: script/package/cwd builtin setup; requires stage 1. */
Dart_Handle DM_SetupLibraryContext(DM_IsolateContext* context);

/* Convenience: stages 1 + 2, only on a fresh context. Requires assets setup
 * first. Any partial initialization failure makes this isolate terminal. */
Dart_Handle DM_InitializeIsolate(DM_IsolateContext* context,
                                 const DM_LibraryHooks* hooks);

/* Failed initialize_isolate callback only: context has NOT been published as
 * child callback data. Matching isolate must still be current; an internal
 * scope releases persistent handles, then the native context is consumed.
 * Does not call Dart_ShutdownIsolate. Never use after successful root creation
 * or after returning true from a child callback. NULL is a no-op. */
void DM_AbortIsolateInitialization(DM_IsolateContext* context);

/* Called from the host's Dart shutdown callback with the matching isolate
 * current. Creates its own temporary scope and releases DM persistent handles.
 * No Dart_ShutdownIsolate call, no context deallocation. Live context only;
 * repeated shutdown notification is a no-op. */
void DM_OnIsolateShutdown(DM_IsolateContext* context);

/* Called once after isolate shutdown from the host's cleanup callback. No
 * Dart API calls; consumes/frees context. Also releases an unattached context
 * if Dart isolate creation failed before ownership transfer. */
void DM_OnIsolateCleanup(DM_IsolateContext* context);

/* Called once from the host's group cleanup callback, after all isolate
 * contexts are gone. Also allowed for an unbound, never-transferred context.
 * Success consumes group. Failure preserves it; no current isolate required. */
char* DM_OnIsolateGroupCleanup(DM_IsolateGroupContext* group);

/* Ready application context + current isolate + scope required. arguments is
 * a Dart List<String>, not NULL. Uses the standard main-start trampoline.
 * Synchronous launch success does not mean async main completed. */
Dart_Handle DM_StartMain(DM_IsolateContext* context, Dart_Handle arguments);

/* Current ready isolate + scope. Invokes the pending-immediate trampoline.
 * May run Dart indefinitely; no scheduling budget or error recovery policy. */
Dart_Handle DM_DrainMicrotasks(DM_IsolateContext* context);

/* Requires live IO. Available even when called without a current isolate. */
char* DM_GetExitCode(int64_t* out_code);

typedef struct {
  size_t struct_size;
  uint32_t api_major;
  DM_IsolateContext* context;
  const char* script_uri;
  const char* debug_name;
  const Dart_IsolateFlags* flags;
  void* isolate_group_data;
  void* isolate_data;
} DM_IsolateCreationData;

/* No version prefix: pure output, always initialized by the creation call. */
typedef struct {
  Dart_Isolate isolate;
  bool callback_data_transferred;
} DM_IsolateCreationResult;

#define DM_VM_SERVICE_DISABLE_AUTH UINT64_C(0x0001)
#define DM_VM_SERVICE_DISABLE_ORIGIN_CHECK UINT64_C(0x0002)
#define DM_VM_SERVICE_PORT_FALLBACK UINT64_C(0x0004)
#define DM_VM_SERVICE_DETERMINISTIC UINT64_C(0x0008)

typedef struct {
  size_t struct_size;
  uint32_t api_major;
  const char* address;
  int32_t port;
  const char* info_file;
  uint64_t flags;
} DM_VMServiceOptions;

/* Called without a current isolate, normally from create_group. On success
 * returns a fully setup isolate with no current isolate/scope; the host still
 * owns scheduling/runnable policy. Internally created group + later setup
 * failure shuts down the isolate. Inspect callback_data_transferred even on
 * failure: true means only VM callbacks may release context/application data.
 * Flags are copied locally; caller flags and callback-data pointers unchanged.
 */
char* DM_CreateVMServiceIsolate(const DM_IsolateCreationData* creation,
                                const DM_VMServiceOptions* options,
                                const uint8_t* snapshot_data,
                                const uint8_t* snapshot_instructions,
                                DM_IsolateCreationResult* out_result);

char* DM_CreateVMServiceIsolateFromKernel(
    const DM_IsolateCreationData* creation, const DM_VMServiceOptions* options,
    const uint8_t* kernel, intptr_t kernel_size,
    DM_IsolateCreationResult* out_result);

char* DM_CreateKernelServiceIsolate(const DM_IsolateCreationData* creation,
                                    const uint8_t* kernel, intptr_t kernel_size,
                                    DM_IsolateCreationResult* out_result);

/* Thread-safe copy; required includes NUL. NULL buffer + zero capacity is a
 * successful size query. No listener: success with required = 0 (empty buffer).
 * Insufficient capacity: error with required set and buffer cleared. A second
 * call must handle a changed URI/size. Unsupported builds return an error. */
char* DM_GetVMServiceUri(char* buffer, size_t capacity, size_t* required);

char* DM_SetCaptureStdout(bool enabled);

char* DM_SetCaptureStderr(bool enabled);

/* Public Dart callback-compatible functions for host-controlled composition.
 * No current isolate/scope required. Listen recognizes Stdout and Stderr only;
 * it returns false for unsupported/unknown streams. Cancel ignores unknowns. */
bool DM_ServiceStreamListen(const char* stream_id);

void DM_ServiceStreamCancel(const char* stream_id);

/* Compatible with Dart_EmbedderInformationCallback. Call only while IO lives.
 * Writes version, name and RSS fields; name has process lifetime. */
void DM_GetIOEmbedderInformation(Dart_EmbedderInformation* info);

typedef struct DM_NativeLibrary DM_NativeLibrary;

typedef uint32_t DM_NativeLibraryKind;

enum {
  DM_NATIVE_LIBRARY_ABSOLUTE = 0,
  DM_NATIVE_LIBRARY_RELATIVE = 1,
  DM_NATIVE_LIBRARY_SYSTEM = 2,
  DM_NATIVE_LIBRARY_EXECUTABLE = 3,
  DM_NATIVE_LIBRARY_PROCESS = 4
};

typedef struct {
  size_t struct_size;
  uint32_t api_major;
  DM_NativeLibraryKind kind;
  const char* path;
  const char* base_file_path;
} DM_NativeLibraryOptions;

/* Native-only helpers. A successful open always returns a non-NULL DM wrapper,
 * even if the platform represents a process-wide search handle as NULL. */
char* DM_OpenNativeLibrary(const DM_NativeLibraryOptions* options,
                           DM_NativeLibrary** out_library);

/* Symbol addresses follow the target platform's dlsym/FFI convention. The error
 * return, rather than the address alone, determines success. No pointer
 * signature checking.
 */
char* DM_LookupNativeSymbol(DM_NativeLibrary* library, const char* symbol,
                            void** out_address);

/* Success consumes wrapper; failure preserves it. Same-library operations
 * must be serialized, and no cached symbol may be used after successful close.
 * PROCESS releases only the wrapper; it never unloads the process's modules. */
char* DM_CloseNativeLibrary(DM_NativeLibrary* library);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* DM_API_H_ */

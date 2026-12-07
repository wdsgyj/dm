/* Internal session/RPC host policy. Not the public DM embedder API. */
#ifndef DM_INTERNAL_SESSION_H
#define DM_INTERNAL_SESSION_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define DM_ABI_VERSION 8u
#define DM_PROTOCOL_VERSION 4u
#define DM_MAX_ARGUMENTS 32u
#define DM_MAX_PAYLOAD_BYTES 1048576u

/* Local prototype ABI. All libraries/programs must match the SDK manifest. */
typedef struct DmExecutor DmExecutor;
typedef struct DmSession DmSession;
typedef int32_t DmStatus;

enum {
  DM_OK = 0,
  DM_INVALID_ARGUMENT = 1,
  DM_CONFIGURATION_CONFLICT = 2,
  DM_TIMEOUT = 3,
  DM_CLOSED = 4,
  DM_DART_ERROR = 5,
  DM_BACKPRESSURE = 6,
  DM_NOT_READY = 7,
  DM_NOT_SUPPORTED = 8,
  DM_HELP_REQUESTED = 9,
  DM_VERSION_REQUESTED = 10
};

enum {
  DM_VALUE_NULL = 0,
  DM_VALUE_BOOL = 1,
  DM_VALUE_INT64 = 2,
  DM_VALUE_DOUBLE = 3,
  DM_VALUE_UTF8 = 4,
  DM_VALUE_BYTES = 5
};

typedef struct {
  int32_t kind;
  int32_t reserved; /* zero */
  int64_t integer;  /* BOOL: 0/1, INT64: value */
  double real;
  const uint8_t* data; /* UTF8/BYTES only; may contain NUL */
  uint64_t size;       /* bytes, not code points; maximum 1 MiB */
} DmValue;

/* Value constructors do not allocate or take ownership. send() copies buffers.
 */
static inline DmValue dm_value_null(void) {
  DmValue v = {DM_VALUE_NULL, 0, 0, 0, 0, 0};
  return v;
}

static inline DmValue dm_value_bool(int32_t value) {
  DmValue v = {DM_VALUE_BOOL, 0, value, 0, 0, 0};
  return v;
}

static inline DmValue dm_value_int64(int64_t value) {
  DmValue v = {DM_VALUE_INT64, 0, value, 0, 0, 0};
  return v;
}

static inline DmValue dm_value_double(double value) {
  DmValue v = {DM_VALUE_DOUBLE, 0, 0, value, 0, 0};
  return v;
}

static inline DmValue dm_value_utf8(const void* data, uint64_t size) {
  DmValue v = {DM_VALUE_UTF8, 0, 0, 0, (const uint8_t*)data, size};
  return v;
}

static inline DmValue dm_value_bytes(const void* data, uint64_t size) {
  DmValue v = {DM_VALUE_BYTES, 0, 0, 0, (const uint8_t*)data, size};
  return v;
}

enum {
  DM_EVENT_READY = 1,
  DM_EVENT_REPLY = 2,
  DM_EVENT_ERROR = 3,
  DM_EVENT_CLOSED = 4,
  DM_EVENT_IDLE =
      5, /* no live Dart ports; value.INT64 is standalone exitCode */
  DM_EVENT_UNHANDLED_EXCEPTION = 6 /* session policy decides whether to close */
};

typedef struct {
  int32_t kind;
  int32_t code;
  int64_t request_id;      /* zero for lifecycle events */
  DmValue value;           /* borrowed until callback returns; copy to retain */
  const char* message;     /* borrowed UTF8, NUL-terminated */
  const char* stack_trace; /* borrowed UTF8; empty when unavailable */
} DmEvent;

/* Serialized on an SDK callback worker; never assume a UI thread. Do not
 * block waiting for another event. context survives through CLOSED, the last
 * event. Every accepted request has exactly one REPLY, including close/error.
 * UNHANDLED_EXCEPTION: code=DM_DART_ERROR, request_id=0, message + stack_trace;
 * reports uncaught root-isolate errors; CLOSE_ON_ERROR closes the session.
 * The embedded default preserves the session and outstanding requests.
 * This includes timers, unawaited Futures and microtasks; it cannot identify a
 * responsible request. The host may call dm_session_close() from this callback.
 * ERROR is terminal. All event fields are borrowed until the callback returns.
 * Global exception text/stack are bounded diagnostics and may be truncated. */
typedef void (*DmEventCallback)(void* context, const DmEvent* event);

typedef struct {
  uint32_t struct_size;
  uint32_t abi_version;
  void* context;

  /* Thread-safe, nonblocking wakeup; return 1 when queued, 0 if unavailable.
   * Called under SDK locks: NEVER call pump/session APIs inline or wait for
   * the selected thread. Coalesce notifications; enqueue the numeric token. */
  int32_t (*wake)(void* context, uint64_t token);

  /* Called on the pump thread; 1 iff it is the selected host thread. */
  int32_t (*is_current)(void* context);

  /* Optional pair. Called once at create/final release; either may run on
   * any SDK/caller thread. Without the pair, context must outlive executor. */
  void (*retain)(void* context);
  void (*release)(void* context);
} DmExecutorOptions;

DmStatus dm_executor_create(const DmExecutorOptions* options, DmExecutor** out);

/* Host invokes this on its selected thread for a queued token. Stale tokens
 * are safe no-ops. Does not run/stop a host loop. One executor per session.
 * Call close before stopping the loop; successful wake does not prove that
 * the host will eventually pump it. No automatic thread creation/migration. */
void dm_executor_pump(uint64_t token);

void dm_executor_release(DmExecutor* executor);

/* STANDALONE grants the maximum exit permission; session policy may restrict
 * it. MAIN selects standard main startup independently of the output artifact.
 */
enum { DM_PROGRAM_STANDALONE = 1u, DM_PROGRAM_MAIN = 2u };

typedef struct {
  uint32_t struct_size;
  uint32_t abi_version;
  uint32_t protocol_version;
  uint32_t flags; /* DM_PROGRAM_*; generated by dm */
  const uint8_t* snapshot_data;
  const uint8_t* snapshot_text;
  const char* program_id;
  const char* runtime_build_id; /* must equal dm_runtime_build_id() */
} DmProgram;

/* Implemented in the generated combined program archive.
 * One fixed business program per process. Descriptor/code live to process exit.
 */
const DmProgram* dm_program_get(void);

const char* dm_runtime_build_id(void);

/* Profile only. Configure once before first session/VM initialization. Starts
 * the VM Service on IPv4 loopback with auth codes; port=0 selects a free port.
 * The service belongs to the process VM and survives session closure. Release
 * returns NOT_SUPPORTED. No debugger, breakpoints or hot reload are provided.
 */
DmStatus dm_service_configure(uint16_t port);

/* Thread-safe copied HTTP URI including auth token. required includes NUL.
 * NOT_READY until listening; insufficient capacity is INVALID_ARGUMENT with
 * required set. URI is only usable while the process remains alive. */
DmStatus dm_service_uri(char* buffer, uint64_t capacity, uint64_t* required);

/* Process options are copied, validated and fixed before the first VM start.
 * VM flags use upstream --name[=value] spelling, without shell parsing.
 * Managed AOT/debug/reload/asset settings cannot be overridden. NULL strings
 * use defaults. Reconfiguration after first open is a configuration conflict.
 */
enum {
  DM_RUNTIME_NETWORK_PROFILING = 1u,
  DM_RUNTIME_PROFILE_MICROTASKS = 2u,
  DM_RUNTIME_SHORT_SOCKET_READ = 4u,
  DM_RUNTIME_SHORT_SOCKET_WRITE = 8u,
  DM_RUNTIME_DELAYED_FILEWATCH = 16u,
  DM_RUNTIME_DETERMINISTIC = 32u,
  DM_RUNTIME_DISABLE_EXIT = 64u,
  DM_RUNTIME_SUPPRESS_CORE_DUMP = 128u,
  DM_RUNTIME_TRACE_LOADING = 256u,
  DM_RUNTIME_SYSTEM_ISOLATE = 512u,
  DM_RUNTIME_LONG_SSL_EVALUATION = 1024u,
  DM_RUNTIME_BYPASS_SYSTEM_ROOTS = 2048u
};

enum {
  DM_SERVICE_DISABLE_AUTH = 1u,
  DM_SERVICE_DISABLE_ORIGIN_CHECK = 2u,
  DM_SERVICE_DETERMINISTIC = 4u,
  DM_SERVICE_PORT_FALLBACK = 8u,
  DM_SERVICE_NO_AUTOSTART = 16u
};

typedef struct {
  uint32_t struct_size, abi_version;
  const char*
      address; /* NULL: IPv4 loopback; caller controls network exposure */
  const char* info_file; /* optional service-info JSON path */
  uint16_t port;         /* 0: choose a free port */
  uint16_t reserved;     /* zero */
  uint32_t flags;
} DmServiceOptions;

static inline DmServiceOptions dm_service_options_init(void) {
  DmServiceOptions o = {sizeof(o), DM_ABI_VERSION, 0, 0, 0, 0, 0};
  return o;
}

typedef struct {
  uint32_t struct_size, abi_version;
  const char* executable;
  const char* const* vm_flags;
  uint32_t vm_flag_count;
  uint32_t flags;
  const DmServiceOptions*
      service; /* NULL: disabled unless configured separately */
  const char* root_certs_file;
  const char* root_certs_cache;
  const char* namespace_root; /* upstream filesystem namespace, Linux/Android */
  const char* resolved_executable;
  const char* script_uri_override;
  const char* packages_override;
  const char* const* executable_arguments; /* Platform.executableArguments */
  uint32_t executable_argument_count;
  const char* cleanup_directory; /* explicit opt-in; remove recursively on
                                    shutdown/exit */
  const char*
      exit_depfile; /* AOT runtime depfile has an empty dependency list */
  const char* exit_depfile_target;
} DmRuntimeOptions;

DmStatus dm_runtime_configure(const DmRuntimeOptions* options);

/* Optional standalone-compatible option parser. Arguments are already split
 * (DART_VM_OPTIONS uses commas), copied synchronously, never read implicitly.
 * Same configuration lock and product restrictions as configure(). */
DmStatus dm_runtime_configure_arguments(const char* executable, uint32_t count,
                                        const char* const* arguments);

/* Static version string; available before VM initialization. */
const char* dm_runtime_version(void);

/* Optional irreversible process VM shutdown. Call after CLOSED and before
 * releasing host resources. Rejects an active session; no later open allowed.
 * Call from a host thread, outside event callbacks; drains queued callbacks and
 * joins runtime workers. Repeated calls return the first shutdown result.
 * Session close alone preserves the VM and permits reopening. */
DmStatus dm_runtime_shutdown(void);

/* Copied at open; no cwd/environment changes or implicit environment parsing.
 * startup_arguments are for MAIN programs; independent of request size limits.
 * script_uri follows Dart Platform.script URI rules (file/package/dart/data/
 * http/https); NULL uses data:application/vnd.dm,embedded.
 * package_config_uri is optional and must be an absolute URI when provided. */
typedef struct {
  uint32_t struct_size, abi_version;
  const char* script_uri;
  const char* package_config_uri;
  const char* const* startup_arguments;
  uint32_t startup_argument_count;
} DmSessionContext;

enum {
  DM_SESSION_ALLOW_EXIT = 1u,
  DM_SESSION_CLOSE_ON_ERROR = 2u,
  DM_SESSION_CLOSE_ON_IDLE = 4u
};

typedef struct {
  uint32_t struct_size, abi_version;
  uint32_t flags;
} DmSessionBehavior;

static inline DmRuntimeOptions dm_runtime_options_init(void) {
  DmRuntimeOptions o = {
      sizeof(o), DM_ABI_VERSION, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
      0};

  return o;
}

static inline DmSessionContext dm_session_context_init(void) {
  DmSessionContext o = {sizeof(o), DM_ABI_VERSION, 0, 0, 0, 0};
  return o;
}

static inline DmSessionBehavior dm_session_behavior_embedded(void) {
  DmSessionBehavior o = {sizeof(o), DM_ABI_VERSION, 0};
  return o;
}

static inline DmSessionBehavior dm_session_behavior_standalone(void) {
  DmSessionBehavior o = {sizeof(o), DM_ABI_VERSION,
                         DM_SESSION_ALLOW_EXIT | DM_SESSION_CLOSE_ON_ERROR |
                             DM_SESSION_CLOSE_ON_IDLE};
  return o;
}

typedef struct {
  uint32_t struct_size;
  uint32_t abi_version;
  const DmProgram* program;
  DmExecutor* executor;
  uint32_t startup_timeout_ms;   /* 1..60000; does not interrupt Dart/FFI */
  uint32_t max_pending_requests; /* 1..256 */
  const DmSessionContext*
      context; /* NULL: logical script URI, no startup args */
  const DmSessionBehavior* behavior; /* NULL: safe embedded behavior */
} DmSessionOptions;

/* Synchronous validation/reservation/enqueue; no callback on rejection.
 * First open initializes the process VM on the selected host thread. One
 * active root session; after CLOSED the same program may reopen on a new
 * executor. Callback may run before this call returns. */
DmStatus dm_session_open(const DmSessionOptions* options,
                         DmEventCallback callback, void* context,
                         DmSession** out);

/* Thread-safe copied submission. Positional arguments only; 0..32 values.
 * Zero args: arguments=NULL, argument_count=0. Explicit null is a DmValue.
 * Trailing optional arguments may be omitted by reducing argument_count;
 * omitted and null are distinct. Combined UTF8/BYTES payload <= 1 MiB.
 * arguments and buffers are copied before return. route is 1..64 bytes.
 * Invalid C values/count, not-ready/duplicate-ID/backpressure reject without
 * a REPLY. Export signature mismatch returns REPLY/DM_INVALID_ARGUMENT;
 * business exceptions return REPLY/DM_DART_ERROR. IDs must be positive. */
DmStatus dm_session_send(DmSession* session, int64_t request_id,
                         const char* route, const DmValue* arguments,
                         uint32_t argument_count);

/* Idempotent async close. Finishes accepted requests, then CLOSED. Does not
 * stop the host loop, unload the program, or clean up the process VM. If Dart
 * is running or the host stops pumping, close completion must wait. */
DmStatus dm_session_close(DmSession* session);

/* Request close before release. Concurrent operations require a live caller
 * handle; release must not race use of that handle. Context survives to CLOSED.
 */
void dm_session_release(DmSession* session);

#ifdef __cplusplus
}
#endif
#endif

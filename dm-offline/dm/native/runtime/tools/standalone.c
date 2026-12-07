#define _POSIX_C_SOURCE 200809L
#define _XOPEN_SOURCE 700
#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "internal/dm_session.h"

#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

/* Optional executable host. All execution/lifecycle work uses public dm APIs;
 * no standalone object is merged into c-archive output. */
typedef struct {
  pthread_mutex_t lock;
  pthread_cond_t changed;
  pthread_t owner;
  uint64_t token;
  int ready, idle, failed, closed, exit_code;
} Host;

static int32_t wake(void* context, uint64_t token) {
  Host* host = context;
  pthread_mutex_lock(&host->lock);
  host->token = token;
  pthread_cond_signal(&host->changed);
  pthread_mutex_unlock(&host->lock);
  return 1;
}

static int32_t is_current(void* context) {
  return pthread_equal(((Host*)context)->owner, pthread_self()) != 0;
}

static void event(void* context, const DmEvent* e) {
  Host* host = context;
  pthread_mutex_lock(&host->lock);
  switch (e->kind) {
    case DM_EVENT_READY:
      host->ready = 1;
      break;
    case DM_EVENT_IDLE:
      host->idle = 1;
      host->exit_code = (int)e->value.integer;
      break;
    case DM_EVENT_REPLY:
      if (e->code) {
        host->failed = 1;
      }
      break;
    case DM_EVENT_ERROR:
      host->failed = 1;
      break;
    case DM_EVENT_UNHANDLED_EXCEPTION:
      host->failed = 1;
      break;
    case DM_EVENT_CLOSED:
      host->closed = 1;
      break;
  }
  if (e->kind == DM_EVENT_UNHANDLED_EXCEPTION) {
    fprintf(stderr, "Unhandled exception:\n");
  }
  if (e->code && e->message && *e->message) {
    fprintf(stderr, "%s\n", e->message);
  }
  if (e->stack_trace && *e->stack_trace) {
    fprintf(stderr, "%s\n", e->stack_trace);
  }
  pthread_cond_signal(&host->changed);
  pthread_mutex_unlock(&host->lock);
}

/* Match standalone Dart: DART_VM_OPTIONS is comma separated, no shell parsing.
 * Business argv is never interpreted as VM flags. Embedding does not use this.
 */
static DmStatus configure(const char* executable, int* service) {
  const char* env = getenv("DART_VM_OPTIONS");
  char* storage = env ? strdup(env) : NULL;
  size_t count = 0;
  if (storage && *storage) {
    count = 1;
    for (const char* p = storage; *p; ++p) {
      if (*p == ',' && p[1]) {
        ++count;
      }
    }
  }
  const char** flags = count ? calloc(count, sizeof(char*)) : NULL;
  if ((env && !storage) || (count && !flags)) {
    free(storage);
    free(flags);
    return DM_DART_ERROR;
  }
  char* cursor = storage;
  for (size_t i = 0; i < count; ++i) {
    char* end = strchr(cursor, ',');
    if (end) {
      *end = 0;
    }
    flags[i] = cursor;
    if (!strncmp(cursor, "--enable-vm-service", 19) ||
        !strncmp(cursor, "--enable_vm_service", 19)) {
      *service = 1;
    }
    cursor = end ? end + 1 : cursor + strlen(cursor);
  }
  DmStatus code =
      dm_runtime_configure_arguments(executable, (uint32_t)count, flags);
  free(flags);
  free(storage);
  return code;
}

static char* script_uri(const char* executable) {
  char resolved[PATH_MAX];
  const char* path = realpath(executable, resolved);
  if (!path) {
#ifdef __APPLE__
    uint32_t size = sizeof(resolved);
    if (_NSGetExecutablePath(resolved, &size)) {
      return NULL;
    }
#else
    ssize_t size = readlink("/proc/self/exe", resolved, sizeof(resolved) - 1);
    if (size < 0) {
      return NULL;
    }
    resolved[size] = 0;
#endif
    path = resolved;
  }
  const char hex[] = "0123456789ABCDEF";
  char* result = malloc(strlen(path) * 3 + 8);
  if (!result) {
    return NULL;
  }
  strcpy(result, "file://");
  char* out = result + 7;
  for (const unsigned char* p = (const unsigned char*)path; *p; ++p) {
    unsigned char c = *p;
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
        (c >= '0' && c <= '9') || strchr("/-._~", c)) {
      *out++ = (char)c;
    } else {
      *out++ = '%';
      *out++ = hex[c >> 4];
      *out++ = hex[c & 15];
    }
  }
  *out = 0;
  return result;
}

int main(int argc, char** argv) {
  Host host = {.lock = PTHREAD_MUTEX_INITIALIZER,
               .changed = PTHREAD_COND_INITIALIZER};
  host.owner = pthread_self();
  int service = 0;
  DmStatus code = configure(argv[0], &service);
  if (code == DM_VERSION_REQUESTED) {
    printf("Dart SDK version: %s\n", dm_runtime_version());
    return 0;
  }
  if (code == DM_HELP_REQUESTED) {
    printf(
        "Usage: %s [arguments to main]\n"
        "DART_VM_OPTIONS: comma-separated runtime options.\n"
        "  --root-certs-file=<path>, --root-certs-cache=<path>\n"
        "  --deterministic, --disable-exit, --suppress-core-dump\n"
        "  --enable-vm-service[=<port>[/<address>]] (Profile runtime)\n"
        "  --write-service-info=<path>, --enable-service-port-fallback\n"
        "Assertions, debugging, hot reload and assets are disabled.\n",
        argv[0]);
    return 0;
  }
  char* script = script_uri(argv[0]);
  if (code || !script) {
    fprintf(stderr, "dart-app: runtime configuration rejected (%d)\n", code);
    free(script);
    return 255;
  }
  DmExecutorOptions executor_options = {sizeof(executor_options),
                                        DM_ABI_VERSION,
                                        &host,
                                        wake,
                                        is_current,
                                        NULL,
                                        NULL};
  DmExecutor* executor = NULL;
  DmSession* session = NULL;
  code = dm_executor_create(&executor_options, &executor);
  if (!code) {
    DmSessionContext context = dm_session_context_init();
    context.script_uri = script;
    context.startup_arguments = (const char* const*)(argv + 1);
    context.startup_argument_count = (uint32_t)(argc - 1);
    DmSessionBehavior behavior = dm_session_behavior_standalone();
    DmSessionOptions options = {
        sizeof(options), DM_ABI_VERSION, dm_program_get(), executor, 30000, 256,
        &context,        &behavior};
    code = dm_session_open(&options, event, &host, &session);
  }
  free(script);
  if (code) {
    fprintf(stderr, "dart-app: initialization rejected (%d)\n", code);
    dm_executor_release(executor);
    return 255;
  }
  int closing = 0, announced = 0;
  for (;;) {
    pthread_mutex_lock(&host.lock);
    while (!host.token && !host.closed &&
           !((host.idle || host.failed) && !closing)) {
      pthread_cond_wait(&host.changed, &host.lock);
    }
    uint64_t token = host.token;
    host.token = 0;
    int finished = host.idle || host.failed, closed = host.closed;
    pthread_mutex_unlock(&host.lock);
    if (closed) {
      break;
    }
    if (service && !announced) {
      char uri[1024];
      uint64_t required;
      if (dm_service_uri(uri, sizeof(uri), &required) == DM_OK) {
        fprintf(stdout, "The Dart VM service is listening on %s\n", uri);
        fflush(stdout);
        announced = 1;
      }
    }
    if (finished && !closing) {
      dm_session_close(session);
      closing = 1;
    }
    if (token) {
      dm_executor_pump(token);
    }
  }
  dm_session_release(session);
  dm_executor_release(executor);
  code = dm_runtime_shutdown();
  int failed = host.failed;
  pthread_cond_destroy(&host.changed);
  pthread_mutex_destroy(&host.lock);
  return failed || code ? 255 : host.exit_code;
}

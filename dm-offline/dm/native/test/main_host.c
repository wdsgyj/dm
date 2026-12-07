#define _POSIX_C_SOURCE 200809L
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#include "../runtime/core/include/internal/dm_session.h"
/* Internal session-policy regression host. Public embedding uses
 * extension_api.c. The archive contains the main entry behavior, with no
 * process-exit permission or standalone host.
 */
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static pthread_t owner;
static uint64_t token;
static int closed, failed;

static int32_t wake(void* context, uint64_t value) {
  (void)context;
  pthread_mutex_lock(&lock);
  token = value;
  pthread_cond_signal(&changed);
  pthread_mutex_unlock(&lock);
  return 1;
}

static int32_t current(void* context) {
  (void)context;
  return pthread_equal(owner, pthread_self());
}

static void event(void* context, const DmEvent* value) {
  (void)context;
  pthread_mutex_lock(&lock);
  if (value->kind == DM_EVENT_CLOSED) {
    closed = 1;
  }
  if (value->code) {
    failed = 1;
    fprintf(stderr, "%s\n%s\n", value->message, value->stack_trace);
  }
  pthread_cond_signal(&changed);
  pthread_mutex_unlock(&lock);
}

int main(int argc, char** argv) {
  owner = pthread_self();
  DmRuntimeOptions runtime = dm_runtime_options_init();
  runtime.flags = DM_RUNTIME_DETERMINISTIC | DM_RUNTIME_SHORT_SOCKET_READ |
                  DM_RUNTIME_SHORT_SOCKET_WRITE | DM_RUNTIME_DELAYED_FILEWATCH |
                  DM_RUNTIME_LONG_SSL_EVALUATION |
                  DM_RUNTIME_BYPASS_SYSTEM_ROOTS;
  runtime.root_certs_file = getenv("DM_TEST_ROOT_CERT");
  const char* vm_arguments[] = {"--deterministic"};
  runtime.executable_arguments = vm_arguments;
  runtime.executable_argument_count = 1;
  if (dm_runtime_configure(&runtime)) {
    return 1;
  }
  DmExecutorOptions eo = {sizeof(eo), DM_ABI_VERSION, NULL, wake,
                          current,    NULL,           NULL};
  DmExecutor* executor = NULL;
  if (dm_executor_create(&eo, &executor)) {
    return 2;
  }
  DmSessionContext context = dm_session_context_init();
  context.script_uri = "data:application/vnd.dm,embedded-main";
  context.startup_arguments = (const char* const*)(argv + 1);
  context.startup_argument_count = (uint32_t)(argc - 1);
  DmSessionBehavior behavior = dm_session_behavior_embedded();
  behavior.flags = DM_SESSION_CLOSE_ON_ERROR | DM_SESSION_CLOSE_ON_IDLE;
  DmSessionOptions options = {sizeof(options), DM_ABI_VERSION, dm_program_get(),
                              executor,        5000,           16,
                              &context,        &behavior};
  DmSession* session = NULL;
  if (dm_session_open(&options, event, NULL, &session)) {
    return 3;
  }
  struct timespec deadline;
  clock_gettime(CLOCK_REALTIME, &deadline);
  deadline.tv_sec += 20;
  for (;;) {
    pthread_mutex_lock(&lock);
    if (closed) {
      pthread_mutex_unlock(&lock);
      break;
    }
    uint64_t value = token;
    token = 0;
    int timeout = !value && pthread_cond_timedwait(&changed, &lock, &deadline);
    pthread_mutex_unlock(&lock);
    if (timeout) {
      return 4;
    }
    if (value) {
      dm_executor_pump(value);
    }
  }
  dm_session_release(session);
  dm_executor_release(executor);
  if (dm_runtime_shutdown() != DM_OK) {
    return 5;
  }
  puts("PUBLIC_C_API_MAIN_PASS");
  return failed;
}

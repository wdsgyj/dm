#define _POSIX_C_SOURCE 200809L
#include <inttypes.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "../runtime/core/include/internal/dm_session.h"

/* Regression host: drive the executor and assert each typed reply. */
static struct {
  pthread_mutex_t lock;
  pthread_cond_t changed;
  pthread_t owner;
  uint64_t token;
  int ready, closed, failed;
  int64_t replied;
} host = {.lock = PTHREAD_MUTEX_INITIALIZER,
          .changed = PTHREAD_COND_INITIALIZER};

static int32_t wake(void* context, uint64_t token) {
  (void)context;
  pthread_mutex_lock(&host.lock);
  host.token = token;
  pthread_cond_signal(&host.changed);
  pthread_mutex_unlock(&host.lock);
  return 1;
}

static int32_t is_current(void* context) {
  (void)context;
  return pthread_equal(host.owner, pthread_self());
}

static void on_event(void* context, const DmEvent* e) {
  (void)context;
  pthread_mutex_lock(&host.lock);
  if (e->kind == DM_EVENT_READY) {
    host.ready = 1;
  }
  if (e->kind == DM_EVENT_CLOSED) {
    host.closed = 1;
  }
  if (e->code) {
    fprintf(stderr, "Error: %s (%d)\n", e->message, e->code);
    host.failed = 1;
  }
  if (e->kind == DM_EVENT_REPLY) {
    int valid = 0;
    switch (e->request_id) {
      case 1:
      case 2:
        valid = e->value.kind == DM_VALUE_INT64 && e->value.integer == 42;
        break;
      case 3:
        valid = e->value.kind == DM_VALUE_INT64 && e->value.integer == 425;
        break;
      case 4:
      case 8:
        valid = e->value.kind == DM_VALUE_NULL;
        break;
      case 5:
        valid = e->value.kind == DM_VALUE_UTF8 && e->value.size == 16 &&
                !memcmp(e->value.data, "prefix|default|1", 16);
        break;
      case 6:
        valid = e->value.kind == DM_VALUE_UTF8 && e->value.size == 15 &&
                !memcmp(e->value.data, "prefix|<null>|1", 15);
        break;
      case 7:
        valid = e->value.kind == DM_VALUE_UTF8 && e->value.size == 5 &&
                !memcmp(e->value.data, "hello", 5);
        break;
      case 9:
        valid = e->value.kind == DM_VALUE_INT64 && e->value.integer == 99;
        break;
    }
    if (!valid) {
      fprintf(stderr, "Unexpected typed reply: %" PRId64 "\n", e->request_id);
      host.failed = 1;
    }
    printf("reply #%-2" PRId64 " = ", e->request_id);
    switch (e->value.kind) {
      case DM_VALUE_NULL:
        puts("null / void");
        break;
      case DM_VALUE_BOOL:
        puts(e->value.integer ? "true" : "false");
        break;
      case DM_VALUE_INT64:
        printf("%" PRId64 "\n", e->value.integer);
        break;
      case DM_VALUE_DOUBLE:
        printf("%g\n", e->value.real);
        break;
      case DM_VALUE_UTF8:
        printf("\"%.*s\"\n", (int)e->value.size, (const char*)e->value.data);
        break;
      case DM_VALUE_BYTES:
        printf("bytes[%" PRIu64 "]\n", e->value.size);
        break;
    }
    host.replied = e->request_id;
  }
  pthread_cond_signal(&host.changed);
  pthread_mutex_unlock(&host.lock);
}

static void pump_until(int64_t request, int closing) {
  struct timespec deadline;
  clock_gettime(CLOCK_REALTIME, &deadline);
  deadline.tv_sec += 30;
  for (;;) {
    pthread_mutex_lock(&host.lock);
    int done = closing ? host.closed
                       : (request ? host.replied == request : host.ready);
    if (done) {
      pthread_mutex_unlock(&host.lock);
      return;
    }
    uint64_t token = host.token;
    host.token = 0;
    if (!token &&
        pthread_cond_timedwait(&host.changed, &host.lock, &deadline)) {
      fputs("Host event loop timed out\n", stderr);
      exit(1);
    }
    pthread_mutex_unlock(&host.lock);
    if (token) {
      dm_executor_pump(token);
    }
  }
}

static void require(DmStatus code) {
  if (code) {
    fprintf(stderr, "Submission failed: %d\n", code);
    exit(1);
  }
}

static void invoke(DmSession* session, int64_t id, const char* name,
                   const DmValue* args, uint32_t count) {
  require(dm_session_send(session, id, name, args, count));
  pump_until(id, 0);
}

int main(void) {
  host.owner = pthread_self();
  DmExecutor* executor = NULL;
  DmExecutorOptions executor_options = {sizeof(executor_options),
                                        DM_ABI_VERSION,
                                        NULL,
                                        wake,
                                        is_current,
                                        NULL,
                                        NULL};
  require(dm_executor_create(&executor_options, &executor));
  DmSession* session = NULL;
  DmSessionOptions options = {sizeof(options),
                              DM_ABI_VERSION,
                              dm_program_get(),
                              executor,
                              5000,
                              16,
                              NULL,
                              NULL};
  require(dm_session_open(&options, on_event, NULL, &session));
  pump_until(0, 0);

  invoke(session, 1, "answer", NULL, 0);  // answer() => 42
  DmValue numbers[] = {dm_value_int64(17), dm_value_int64(25)};
  invoke(session, 2, "add", numbers, 2);       // add(17,25) => 42
  invoke(session, 3, "multiply", numbers, 2);  // Calculator.multiply => 425
  DmValue nullable = dm_value_null();
  invoke(session, 4, "nullableString", &nullable,
         1);  // null is distinct from omission
  DmValue optional[] = {dm_value_utf8("prefix", 6), dm_value_null()};
  invoke(session, 5, "defaults", optional, 1);  // omitted => Dart default
  invoke(session, 6, "defaults", optional, 2);  // explicit null
  DmValue text = dm_value_utf8("hello", 5);
  invoke(session, 7, "asyncNullable", &text, 1);  // Future<String?>
  DmValue integer = dm_value_int64(99);
  invoke(session, 8, "storeLater", &integer, 1);  // Future<void>
  invoke(session, 9, "readStored", NULL, 0);      // same isolate state => 99

  require(dm_session_close(session));
  pump_until(0, 1);
  dm_session_release(session);
  dm_executor_release(executor);
  if (!host.failed) {
    puts("DM_TYPED_CALLS_PASS");
  }
  return host.failed ? 1 : 0;
}

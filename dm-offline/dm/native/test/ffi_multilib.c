#define _POSIX_C_SOURCE 200809L
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#include "../runtime/core/include/internal/dm_session.h"

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static pthread_t owner;
static uint64_t token;
static int ready, reply, closed, failed;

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
  if (value->kind == DM_EVENT_READY) {
    ready = 1;
  }
  if (value->kind == DM_EVENT_REPLY) {
    reply = value->request_id == 1 && value->code == DM_OK &&
            value->value.kind == DM_VALUE_UTF8 && value->value.size == 12 &&
            !memcmp(value->value.data, "IOS_FFI_PASS", 12);
    if (!reply) {
      fprintf(stderr, "Unexpected FFI reply: id=%lld code=%d kind=%d\n",
              (long long)value->request_id, value->code, value->value.kind);
    }
    if (!reply) {
      failed = 1;
    }
  }
  if (value->kind == DM_EVENT_ERROR ||
      value->kind == DM_EVENT_UNHANDLED_EXCEPTION) {
    fprintf(stderr, "Dart error: %s\n", value->message);
    failed = 1;
  }
  if (value->kind == DM_EVENT_CLOSED) {
    closed = 1;
  }
  pthread_cond_signal(&changed);
  pthread_mutex_unlock(&lock);
}

int main(void) {
  owner = pthread_self();
  DmExecutor* executor = NULL;
  DmSession* session = NULL;
  DmExecutorOptions executor_options = {sizeof(executor_options),
                                        DM_ABI_VERSION,
                                        NULL,
                                        wake,
                                        current,
                                        NULL,
                                        NULL};
  if (dm_executor_create(&executor_options, &executor) != DM_OK) {
    return 1;
  }
  DmSessionOptions session_options = {sizeof(session_options),
                                      DM_ABI_VERSION,
                                      dm_program_get(),
                                      executor,
                                      5000,
                                      8,
                                      NULL,
                                      NULL};
  if (dm_session_open(&session_options, event, NULL, &session) != DM_OK) {
    return 2;
  }
  int sent = 0, closing = 0;
  const time_t deadline = time(NULL) + 30;
  for (;;) {
    pthread_mutex_lock(&lock);
    if (!token && !closed && !(ready && !sent)) {
      struct timespec tick;
      clock_gettime(CLOCK_REALTIME, &tick);
      tick.tv_nsec += 10000000;
      if (tick.tv_nsec >= 1000000000) {
        tick.tv_nsec -= 1000000000;
        tick.tv_sec++;
      }
      pthread_cond_timedwait(&changed, &lock, &tick);
    }
    uint64_t next = token;
    token = 0;
    int is_ready = ready, is_reply = reply, is_closed = closed,
        has_failed = failed;
    pthread_mutex_unlock(&lock);
    if (is_closed) {
      break;
    }
    if (time(NULL) >= deadline) {
      fputs("IOS_FFI_TIMEOUT\n", stderr);
      return 3;
    }
    if (is_ready && !sent) {
      if (dm_session_send(session, 1, "ffi.check", NULL, 0) != DM_OK) {
        return 4;
      }
      sent = 1;
    }
    if ((is_reply || has_failed) && !closing) {
      dm_session_close(session);
      closing = 1;
    }
    if (next) {
      dm_executor_pump(next);
    }
  }
  dm_session_release(session);
  dm_executor_release(executor);
  if (!reply || failed) {
    return 5;
  }
  puts("IOS_FFI_PASS");
  return 0;
}

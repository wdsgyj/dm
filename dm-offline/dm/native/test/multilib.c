#define _POSIX_C_SOURCE 200809L
#include <arpa/inet.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#include "../runtime/core/include/internal/dm_session.h"

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static pthread_t owner;
static uint64_t token;
static int ready, replies, closed, failed;
static int service_result;

static int32_t wake(void* ctx, uint64_t t) {
  (void)ctx;
  pthread_mutex_lock(&lock);
  token = t;
  pthread_cond_signal(&changed);
  pthread_mutex_unlock(&lock);
  return 1;
}

static int32_t current(void* ctx) {
  (void)ctx;
  return pthread_equal(owner, pthread_self());
}

static void event(void* ctx, const DmEvent* e) {
  (void)ctx;
  pthread_mutex_lock(&lock);
  if (e->kind == DM_EVENT_READY) {
    ready = 1;
  }
  if (e->kind == DM_EVENT_REPLY) {
    int good = 0;
    switch (e->request_id) {
      case 1:
      case 2:
      case 3:
        good = e->code == DM_OK && e->value.kind == DM_VALUE_INT64 &&
               e->value.integer == 42;
        break;
      case 4:
        good = e->code == DM_OK && e->value.kind == DM_VALUE_NULL;
        break;
      case 5:
      case 6:
        good = e->code == DM_OK && e->value.kind == DM_VALUE_UTF8 &&
               e->value.size == (e->request_id == 5 ? 2u : 4u) &&
               !memcmp(e->value.data, "abab", e->value.size);
        break;
      case 7:
        good = e->code == DM_INVALID_ARGUMENT;
        break;
    }
    if (!good) {
      fprintf(stderr, "Bad reply %lld code=%d kind=%d\n",
              (long long)e->request_id, e->code, e->value.kind);
      failed = 1;
    }
    replies++;
  }
  if (e->kind == DM_EVENT_ERROR || e->kind == DM_EVENT_UNHANDLED_EXCEPTION) {
    fprintf(stderr, "%s\n", e->message);
    failed = 1;
  }
  if (e->kind == DM_EVENT_CLOSED) {
    closed = 1;
  }
  pthread_cond_signal(&changed);
  pthread_mutex_unlock(&lock);
}

static int http_rpc(const char* uri, const char* rpc, const char* expected,
                    char* body, size_t capacity) {
  const char* prefix = "http://127.0.0.1:";
  if (strncmp(uri, prefix, strlen(prefix))) {
    return 0;
  }
  char* path = NULL;
  long port = strtol(uri + strlen(prefix), &path, 10);
  if (!path || *path != '/' || !path[1] || port < 1 || port > 65535) {
    return 0;
  }
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    return 0;
  }
  struct timeval timeout = {5, 0};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
  struct sockaddr_in address = {0};
  address.sin_family = AF_INET;
  address.sin_port = htons((uint16_t)port);
  address.sin_addr.s_addr = htonl(0x7f000001u);
  if (connect(fd, (struct sockaddr*)&address, sizeof(address))) {
    close(fd);
    return 0;
  }
  char request[4096];
  int count = snprintf(
      request, sizeof(request),
      "GET %s%s HTTP/1.1\r\nHost: 127.0.0.1:%ld\r\nConnection: close\r\n\r\n",
      path, rpc, port);
  if (count < 0 || (size_t)count >= sizeof(request)) {
    close(fd);
    return 0;
  }
  size_t sent = 0;
  while (sent < (size_t)count) {
    ssize_t size = send(fd, request + sent, (size_t)count - sent, 0);
    if (size <= 0) {
      close(fd);
      return 0;
    }
    sent += (size_t)size;
  }
  size_t used = 0;
  while (used + 1 < capacity) {
    ssize_t size = recv(fd, body + used, capacity - used - 1, 0);
    if (size < 0) {
      close(fd);
      return 0;
    }
    if (!size) {
      break;
    }
    used += (size_t)size;
  }
  body[used] = 0;
  close(fd);
  if (!strstr(body, "200 OK") || !strstr(body, expected) ||
      strstr(body, "\"error\"")) {
    fprintf(stderr, "RPC %s failed: %s\n", rpc, body);
    return 0;
  }
  return 1;
}

static int service_check(void) {
  uint64_t required = 0;
  char uri[1024];
  DmStatus result = dm_service_uri(uri, sizeof(uri), &required);
  if (result == DM_NOT_READY) {
    return 0;
  }
  const char* prefix = "http://127.0.0.1:";
  const char* path = !strncmp(uri, prefix, strlen(prefix))
                         ? strchr(uri + strlen(prefix), '/')
                         : NULL;
  if (result != DM_OK || required != strlen(uri) + 1 || !path || !path[1] ||
      path[1] == '/') {
    return -1;
  }
  char body[262144] = {0};
  if (!http_rpc(uri, "getVM", "\"VM\"", body, sizeof(body))) {
    return -1;
  }
  char* id = strstr(body, "isolates\\/");
  if (!id) {
    fprintf(stderr, "No root isolate in getVM: %s\n", body);
    return -1;
  }
  id += strlen("isolates\\/");
  char* end = strchr(id, '"');
  if (!end || end - id > 100) {
    return -1;
  }
  char isolate[128];
  snprintf(isolate, sizeof(isolate), "isolates/%.*s", (int)(end - id), id);
  const char* methods[] = {"getIsolate", "getMemoryUsage",
                           "getAllocationProfile", "getCpuSamples"};
  const char* types[] = {"\"Isolate\"", "\"MemoryUsage\"",
                         "\"AllocationProfile\"", "\"CpuSamples\""};
  for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); ++i) {
    char rpc[512];
    snprintf(rpc, sizeof(rpc), "%s?isolateId=%s%s", methods[i], isolate,
             i == 3 ? "&timeOriginMicros=0&timeExtentMicros=1000000" : "");
    if (!http_rpc(uri, rpc, types[i], body, sizeof(body))) {
      return -1;
    }
  }
  if (!http_rpc(uri, "getVMTimeline", "\"Timeline\"", body, sizeof(body))) {
    return -1;
  }
  puts("VM_SERVICE_RPC_PASS");
  return 1;
}

static void* service_worker(void* ctx) {
  (void)ctx;
  const time_t deadline = time(NULL) + 10;
  int result;
  do {
    result = service_check();
    if (!result) {
      struct timespec tick = {0, 10000000};
      nanosleep(&tick, NULL);
    }
  } while (!result && time(NULL) < deadline);
  pthread_mutex_lock(&lock);
  service_result = result ? result : -1;
  pthread_cond_signal(&changed);
  pthread_mutex_unlock(&lock);
  return NULL;
}

int main(int argc, char** argv) {
  const int service = argc == 2 && !strcmp(argv[1], "--service");
  owner = pthread_self();
  DmExecutor* ex = NULL;
  DmSession* s = NULL;
  DmExecutorOptions eo = {sizeof(eo), DM_ABI_VERSION, NULL, wake,
                          current,    NULL,           NULL};
  if (service && dm_service_configure(0) != DM_OK) {
    return 10;
  }
  if (dm_executor_create(&eo, &ex)) {
    return 1;
  }
  DmSessionOptions so = {
      sizeof(so), DM_ABI_VERSION, dm_program_get(), ex, 5000, 16, NULL, NULL};
  if (dm_session_open(&so, event, NULL, &s)) {
    return 2;
  }
  int sent = 0, closing = 0, started = 0;
  pthread_t service_thread;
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
    uint64_t t = token;
    token = 0;
    int r = ready, n = replies, c = closed, f = failed,
        checked = service_result;
    pthread_mutex_unlock(&lock);
    if (c) {
      break;
    }
    if (time(NULL) >= deadline) {
      fputs("MULTILIB_TIMEOUT\n", stderr);
      return 11;
    }
    if (r && !sent) {
      DmValue a[] = {dm_value_int64(20), dm_value_int64(22)},
              b[] = {dm_value_int64(6), dm_value_int64(7)};
      DmValue nullable = dm_value_null(),
              text[] = {dm_value_utf8("ab", 2), dm_value_int64(2)};
      if (dm_session_send(s, 1, "app.answer", NULL, 0) ||
          dm_session_send(s, 2, "math.add", a, 2) ||
          dm_session_send(s, 3, "math.multiply", b, 2) ||
          dm_session_send(s, 4, "app.nullable", &nullable, 1) ||
          dm_session_send(s, 5, "app.nullable", text, 1) ||
          dm_session_send(s, 6, "app.nullable", text, 2) ||
          dm_session_send(s, 7, "math.add", text, 2)) {
        return 3;
      }
      sent = 1;
    }
    if (service && !started && n == 7) {
      if (pthread_create(&service_thread, NULL, service_worker, NULL)) {
        return 12;
      }
      started = 1;
    }
    if (checked < 0) {
      failed = 1;
      f = 1;
    }
    if (((n == 7 && (!service || checked)) || f) && !closing) {
      dm_session_close(s);
      closing = 1;
    }
    if (t) {
      dm_executor_pump(t);
    }
  }
  if (started) {
    pthread_join(service_thread, NULL);
  }
  dm_session_release(s);
  dm_executor_release(ex);
  if (!failed) {
    puts("MULTILIB_PASS");
  }
  return failed;
}

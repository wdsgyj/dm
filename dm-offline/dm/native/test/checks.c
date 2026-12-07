#define _POSIX_C_SOURCE 200809L
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "../runtime/core/include/internal/dm_session.h"

#define CHECK(x)                                                   \
  do {                                                             \
    if (!(x)) {                                                    \
      fprintf(stderr, "CHECK FAILED line %d: %s\n", __LINE__, #x); \
      exit(1);                                                     \
    }                                                              \
  } while (0)

typedef struct {
  pthread_mutex_t lock;
  pthread_cond_t changed;
  pthread_t owner;
  uint64_t token, last_token;
  int ready, closed, errors, error_code, replies, last_kind, last_code,
      wrong_thread;
  int retain_count, release_count;
  int64_t last_id, integer;
  double real;
  uint8_t bytes[1048576];
  uint64_t size;
  int unhandled, diagnostic_truncated, close_on_unhandled;
  size_t diagnostic_size;
  DmSession* session;
  char exception_message[1024], exception_stack[4096];
} Host;

static Host h;

static int32_t wake(void* context, uint64_t token) {
  Host* host = context;
  pthread_mutex_lock(&host->lock);
  host->token = host->last_token = token;
  pthread_cond_signal(&host->changed);
  pthread_mutex_unlock(&host->lock);
  return 1;
}

static int32_t current(void* context) {
  Host* host = context;
  return !host->wrong_thread && pthread_equal(host->owner, pthread_self());
}

static void retain(void* context) {
  ++((Host*)context)->retain_count;
}

static void release(void* context) {
  Host* host = context;
  pthread_mutex_lock(&host->lock);
  ++host->release_count;
  pthread_cond_signal(&host->changed);
  pthread_mutex_unlock(&host->lock);
}

static void event(void* context, const DmEvent* e) {
  Host* host = context;
  CHECK(!pthread_equal(host->owner, pthread_self()));
  pthread_mutex_lock(&host->lock);
  CHECK(!host->closed);
  if (e->kind == DM_EVENT_READY) {
    ++host->ready;
  }
  if (e->kind == DM_EVENT_CLOSED) {
    ++host->closed;
  }
  if (e->kind == DM_EVENT_ERROR) {
    ++host->errors;
    host->error_code = e->code;
  }
  DmSession* close_session = NULL;
  if (e->kind == DM_EVENT_UNHANDLED_EXCEPTION) {
    CHECK(e->code == DM_DART_ERROR && e->request_id == 0);
    CHECK(e->message && *e->message && e->stack_trace);
    ++host->unhandled;
    host->diagnostic_size = strlen(e->message);
    host->diagnostic_truncated = strstr(e->message, "[truncated]") != NULL;
    snprintf(host->exception_message, sizeof(host->exception_message), "%s",
             e->message);
    snprintf(host->exception_stack, sizeof(host->exception_stack), "%s",
             e->stack_trace);
    if (host->close_on_unhandled) {
      close_session = host->session;
    }
  }
  if (e->kind == DM_EVENT_REPLY) {
    ++host->replies;
    if (e->code == DM_DART_ERROR && e->request_id == 9) {
      CHECK(e->message && strstr(e->message, "Intentional error"));
      CHECK(e->stack_trace && *e->stack_trace);
    }
    host->last_kind = e->value.kind;
    host->last_code = e->code;
    host->last_id = e->request_id;
    host->integer = e->value.integer;
    host->real = e->value.real;
    host->size = e->value.size;
    CHECK(host->size <= sizeof(host->bytes));
    if (host->size) {
      memcpy(host->bytes, e->value.data, host->size);
    }
  }
  pthread_cond_signal(&host->changed);
  pthread_mutex_unlock(&host->lock);
  if (close_session) {
    CHECK(dm_session_close(close_session) == DM_OK);
  }
}

/* Wait with a deadline so a regression fails instead of hanging CI/device. */
static void until(int* field, int target, int pump) {
  struct timespec deadline;
  clock_gettime(CLOCK_REALTIME, &deadline);
  deadline.tv_sec += 15;
  for (;;) {
    pthread_mutex_lock(&h.lock);
    if (*field >= target) {
      pthread_mutex_unlock(&h.lock);
      return;
    }
    uint64_t token = pump ? h.token : 0;
    if (token) {
      h.token = 0;
    }
    if (!token) {
      int status = pthread_cond_timedwait(&h.changed, &h.lock, &deadline);
      CHECK(status == 0);
    }
    pthread_mutex_unlock(&h.lock);
    if (token) {
      dm_executor_pump(token);
    }
  }
}

static DmExecutor* executor(void) {
  DmExecutor* ex = NULL;
  DmExecutorOptions o = {sizeof(o), DM_ABI_VERSION, &h,     wake,
                         current,   retain,         release};
  CHECK(dm_executor_create(&o, &ex) == DM_OK);
  return ex;
}

static DmSessionOptions options(DmExecutor* ex) {
  DmSessionOptions o = {
      sizeof(o), DM_ABI_VERSION, dm_program_get(), ex, 5000, 2, NULL, NULL};
  return o;
}

static DmSession* open_session(DmExecutor* ex) {
  DmSession* s = NULL;
  DmSessionOptions o = options(ex);
  CHECK(dm_session_open(&o, event, &h, &s) == DM_OK);
  until(&h.ready, 1, 1);
  return s;
}

static void reset(void) {
  pthread_mutex_lock(&h.lock);
  h.ready = h.closed = h.errors = h.replies = h.error_code = h.wrong_thread = 0;
  h.unhandled = h.close_on_unhandled = 0;
  h.session = NULL;
  h.token = 0;
  pthread_mutex_unlock(&h.lock);
}

static void finish(DmSession* s, DmExecutor* ex) {
  CHECK(dm_session_close(s) == DM_OK);
  CHECK(dm_session_close(s) == DM_OK);
  until(&h.closed, 1, 1);
  CHECK(dm_session_send(s, 99, "triple", &(DmValue){.kind = DM_VALUE_INT64},
                        1) == DM_CLOSED);
  dm_session_release(s);
  int expected = h.retain_count;
  dm_executor_release(ex);
  until(&h.release_count, expected, 0);
  dm_executor_pump(h.last_token);  // safe after executor destruction
}

static void call_args(DmSession* s, int64_t id, const char* route,
                      const DmValue* values, uint32_t count) {
  int expected = h.replies + 1;
  CHECK(dm_session_send(s, id, route, values, count) == DM_OK);
  until(&h.replies, expected, 1);
  CHECK(h.last_id == id);
}

static void call(DmSession* s, int64_t id, const char* route, DmValue value) {
  call_args(s, id, route, &value, 1);
}

static void expect_text(const char* text) {
  CHECK(!h.last_code && h.last_kind == DM_VALUE_UTF8 &&
        h.size == strlen(text) && !memcmp(h.bytes, text, h.size));
}

static void* pump_on_other_thread(void* ignored) {
  (void)ignored;
  dm_executor_pump(h.last_token);
  return NULL;
}

int main(void) {
  pthread_mutex_init(&h.lock, NULL);
  pthread_cond_init(&h.changed, NULL);
  h.owner = pthread_self();
  DmExecutor* ex = executor();
  DmSessionOptions o = options(ex);
  DmSession* s = NULL;
  DmProgram program = *dm_program_get();
  program.runtime_build_id = "wrong";
  o.program = &program;
  CHECK(dm_session_open(&o, event, &h, &s) == DM_CONFIGURATION_CONFLICT && !s);
  o = options(ex);
  o.abi_version = 2;
  CHECK(dm_session_open(&o, event, &h, &s) == DM_INVALID_ARGUMENT && !s);
  DmRuntimeOptions runtime = dm_runtime_options_init();
  CHECK(dm_runtime_configure(&runtime) == DM_OK);
  DmSessionBehavior behavior = dm_session_behavior_standalone();
  o = options(ex);
  o.behavior = &behavior;
  CHECK(dm_session_open(&o, event, &h, &s) == DM_CONFIGURATION_CONFLICT && !s);
  s = open_session(ex);
  CHECK(dm_runtime_configure(&runtime) == DM_CONFIGURATION_CONFLICT);
  CHECK(dm_runtime_shutdown() == DM_CONFIGURATION_CONFLICT);
  DmSession* other = NULL;
  o = options(ex);
  CHECK(dm_session_open(&o, event, &h, &other) == DM_CONFIGURATION_CONFLICT &&
        !other);
  puts("PASS validation and single-session reservation");

  call(s, 1, "triple", (DmValue){.kind = DM_VALUE_INT64, .integer = 14});
  CHECK(!h.last_code && h.last_kind == DM_VALUE_INT64 && h.integer == 42);
  call(s, 2, "invert", (DmValue){.kind = DM_VALUE_BOOL, .integer = 1});
  CHECK(!h.last_code && h.last_kind == DM_VALUE_BOOL && h.integer == 0);
  call(s, 3, "half", (DmValue){.kind = DM_VALUE_DOUBLE, .real = 3.5});
  CHECK(!h.last_code && h.last_kind == DM_VALUE_DOUBLE && h.real == 1.75);
  puts("PASS int64 bool double");

  const uint8_t text[] = {'a', 0, 0xe4, 0xb8, 0xad, 'z'};
  uint8_t copy[sizeof(text)];
  memcpy(copy, text, sizeof(text));
  int n = h.replies;
  CHECK(
      dm_session_send(
          s, 4, "echo",
          &(DmValue){.kind = DM_VALUE_UTF8, .data = copy, .size = sizeof(copy)},
          1) == DM_OK);
  memset(copy, '!', sizeof(copy));  // SDK must already own its input
  until(&h.replies, n + 1, 1);
  CHECK(!h.last_code && h.last_kind == DM_VALUE_UTF8 &&
        h.size == sizeof(text) && !memcmp(h.bytes, text, sizeof(text)));
  call(s, 5, "reverse",
       (DmValue){.kind = DM_VALUE_BYTES, .data = text, .size = sizeof(text)});
  CHECK(!h.last_code && h.last_kind == DM_VALUE_BYTES &&
        h.size == sizeof(text));
  for (size_t i = 0; i < sizeof(text); ++i) {
    CHECK(h.bytes[i] == text[sizeof(text) - i - 1]);
  }
  call(s, 6, "echo", (DmValue){.kind = DM_VALUE_UTF8});
  CHECK(!h.last_code && h.size == 0);
  puts("PASS UTF8 bytes embedded-NUL input-copy and empty buffer");

  call(s, 7, "delayed", (DmValue){.kind = DM_VALUE_INT64, .integer = 25});
  CHECK(!h.last_code && h.integer == 25);
  call(s, 8, "fileEcho",
       (DmValue){.kind = DM_VALUE_UTF8, .data = text, .size = sizeof(text)});
  CHECK(!h.last_code && h.size == sizeof(text) &&
        !memcmp(h.bytes, text, sizeof(text)));
  puts("PASS Timer and dart:io");
  call(s, 800, "worker", dm_value_int64(14));
  CHECK(!h.last_code && h.integer == 42);
  call_args(s, 801, "spawnIdle", NULL, 0);
  CHECK(!h.last_code);
  puts(
      "PASS embedded Isolate.run/spawn; live child will be closed with "
      "session");

  call(s, 9, "fail", (DmValue){.kind = DM_VALUE_INT64});
  CHECK(h.last_code == DM_DART_ERROR);
  call(s, 10, "unknown", (DmValue){.kind = DM_VALUE_NULL});
  CHECK(h.last_code == DM_INVALID_ARGUMENT);
  call(s, 11, "triple", (DmValue){.kind = DM_VALUE_UTF8});
  CHECK(h.last_code == DM_INVALID_ARGUMENT);
  const uint8_t invalid[] = {0xff};
  call(s, 12, "echo",
       (DmValue){.kind = DM_VALUE_UTF8, .data = invalid, .size = 1});
  CHECK(h.last_code == DM_INVALID_ARGUMENT);
  CHECK(dm_session_send(s, 13, "triple",
                        &(DmValue){.kind = DM_VALUE_BOOL, .integer = 2},
                        1) == DM_INVALID_ARGUMENT);
  CHECK(dm_session_send(s, 13, "triple",
                        &(DmValue){.kind = DM_VALUE_BYTES, .size = 1048577},
                        1) == DM_INVALID_ARGUMENT);
  puts("PASS business failures types invalid-UTF8 and value limits");

  call_args(s, 100, "answer", NULL, 0);
  CHECK(!h.last_code && h.integer == 42);
  DmValue args[] = {dm_value_int64(17), dm_value_int64(25)};
  call_args(s, 101, "add", args, 2);
  CHECK(!h.last_code && h.integer == 42);
  call_args(s, 102, "multiply", args, 2);
  CHECK(!h.last_code && h.integer == 425);
  DmValue mixed[] = {dm_value_bool(1), dm_value_int64(7), dm_value_double(1.5),
                     dm_value_utf8("hi", 2), dm_value_bytes("\1\2", 2)};
  call_args(s, 103, "formatValues", mixed, 5);
  expect_text("true|7|1.5|hi|1,2");
  puts(
      "PASS zero/multiple positional parameters static methods and mixed "
      "values");

  const char* nullable_routes[] = {"nullableBool",   "nullableInt",
                                   "nullableDouble", "nullableString",
                                   "nullableBytes",  "asyncNullable"};
  for (size_t i = 0; i < sizeof(nullable_routes) / sizeof(nullable_routes[0]);
       ++i) {
    call(s, 110 + (int64_t)i, nullable_routes[i], dm_value_null());
    CHECK(!h.last_code && h.last_kind == DM_VALUE_NULL);
  }
  call(s, 120, "nullableBool", dm_value_bool(0));
  CHECK(!h.last_code && h.last_kind == DM_VALUE_BOOL && !h.integer);
  call(s, 121, "nullableInt", dm_value_int64(INT64_MIN));
  CHECK(!h.last_code && h.integer == INT64_MIN);
  call(s, 122, "nullableInt", dm_value_int64(INT64_MAX));
  CHECK(!h.last_code && h.integer == INT64_MAX);
  call(s, 123, "nullableDouble", dm_value_double(NAN));
  CHECK(!h.last_code && isnan(h.real));
  call(s, 124, "nullableDouble", dm_value_double(INFINITY));
  CHECK(!h.last_code && isinf(h.real));
  call(s, 125, "nullableString", dm_value_utf8("", 0));
  expect_text("");
  call(s, 126, "nullableBytes", dm_value_bytes(NULL, 0));
  CHECK(!h.last_code && h.last_kind == DM_VALUE_BYTES && !h.size);
  call(s, 127, "asyncNullable", dm_value_utf8("async", 5));
  expect_text("async");
  puts(
      "PASS nullable inputs/outputs Future<T?> int64 limits NaN infinity and "
      "empty-vs-null");

  DmValue optional[] = {dm_value_utf8("prefix", 6), dm_value_null(),
                        dm_value_int64(3)};
  call_args(s, 130, "defaults", optional, 1);
  expect_text("prefix|default|1");
  call_args(s, 131, "defaults", optional, 2);
  expect_text("prefix|<null>|1");
  call_args(s, 132, "defaults", optional, 3);
  expect_text("prefix|<null>|3");
  call(s, 133, "store", dm_value_int64(8));
  CHECK(!h.last_code && h.last_kind == DM_VALUE_NULL);
  call_args(s, 134, "readStored", NULL, 0);
  CHECK(!h.last_code && h.integer == 8);
  call(s, 135, "storeLater", dm_value_int64(9));
  CHECK(!h.last_code && h.last_kind == DM_VALUE_NULL);
  call_args(s, 136, "readStored", NULL, 0);
  CHECK(!h.last_code && h.integer == 9);
  puts(
      "PASS optional trailing parameters omission-vs-null void Future<void> "
      "and session state");

  call_args(s, 140, "add", args, 1);
  CHECK(h.last_code == DM_INVALID_ARGUMENT);
  call_args(s, 141, "answer", args, 1);
  CHECK(h.last_code == DM_INVALID_ARGUMENT);
  call(s, 142, "triple", dm_value_null());
  CHECK(h.last_code == DM_INVALID_ARGUMENT);
  call(s, 143, "half", dm_value_int64(1));
  CHECK(h.last_code == DM_INVALID_ARGUMENT);
  call_args(s, 144, "defaults", NULL, 0);
  CHECK(h.last_code == DM_INVALID_ARGUMENT);
  CHECK(dm_session_send(s, 145, "add", NULL, 1) == DM_INVALID_ARGUMENT);
  CHECK(dm_session_send(s, 145, "add", args, DM_MAX_ARGUMENTS + 1) ==
        DM_INVALID_ARGUMENT);
  uint8_t* large = malloc(DM_MAX_PAYLOAD_BYTES);
  CHECK(large);
  memset(large, 'x', DM_MAX_PAYLOAD_BYTES);
  call(s, 146, "echo", dm_value_utf8(large, DM_MAX_PAYLOAD_BYTES));
  CHECK(!h.last_code && h.size == DM_MAX_PAYLOAD_BYTES);
  DmValue oversized[] = {dm_value_bytes(large, DM_MAX_PAYLOAD_BYTES),
                         dm_value_bytes(large, 1)};
  CHECK(dm_session_send(s, 147, "add", oversized, 2) == DM_INVALID_ARGUMENT);
  free(large);
  puts(
      "PASS strict signature rejection argument limit and aggregate payload "
      "boundary");

  call(s, 150, "store", dm_value_int64(99));
  for (int mode = 0; mode < 4; ++mode) {
    int expected = h.unhandled + 1;
    call(s, 151 + mode, "triggerUnhandled", dm_value_int64(mode));
    CHECK(!h.last_code);
    until(&h.unhandled, expected, 1);
    char marker[64];
    snprintf(marker, sizeof(marker), "DM_UNHANDLED_%d", mode);
    CHECK(strstr(h.exception_message, marker));

    // Symbolic stacks carry source names; obfuscated builds retain addresses
    // for offline symbolization with the matching Dart DWARF.
    CHECK(strstr(h.exception_stack, "business.dart") ||
          (strstr(h.exception_stack, "isolate_instructions:") &&
           strstr(h.exception_stack, "_kDartSnapshotText+0x")));
    CHECK(!h.errors && !h.closed);
    call_args(s, 160 + mode, "readStored", NULL, 0);
    CHECK(!h.last_code && h.integer == (mode < 2 ? 99 : 123));
  }
  int globals = h.unhandled;
  call_args(s, 170, "failLater", NULL, 0);
  CHECK(h.last_code == DM_DART_ERROR);
  call(s, 171, "triggerUnhandled", dm_value_int64(4));
  CHECK(!h.last_code);
  call(s, 172, "delayed", dm_value_int64(10));
  CHECK(!h.last_code && h.unhandled == globals);
  call_args(s, 173, "readStored", NULL, 0);
  CHECK(!h.last_code && h.integer == 456);
  call(s, 174, "triggerUnhandled", dm_value_int64(5));
  CHECK(!h.last_code);
  until(&h.unhandled, globals + 3, 1);
  call_args(s, 175, "readStored", NULL, 0);
  CHECK(!h.last_code && h.integer == 789);
  call(s, 176, "triggerUnhandled", dm_value_int64(6));
  CHECK(!h.last_code);
  until(&h.unhandled, globals + 4, 1);
  CHECK(h.diagnostic_truncated && h.diagnostic_size <= DM_MAX_PAYLOAD_BYTES &&
        !h.errors && !h.closed);
  globals = h.unhandled;
  call(s, 179, "triggerUnhandled", dm_value_int64(7));
  CHECK(!h.last_code);
  until(&h.unhandled, globals + 1, 1);
  CHECK(strstr(h.exception_message, "DM_NO_STACK") && !*h.exception_stack);

  // Global events neither manufacture replies nor cancel unrelated requests.
  globals = h.unhandled;
  n = h.replies;
  CHECK(dm_session_send(s, 177, "delayed",
                        &(DmValue){.kind = DM_VALUE_INT64, .integer = 30},
                        1) == DM_OK);
  CHECK(dm_session_send(s, 178, "triggerUnhandled",
                        &(DmValue){.kind = DM_VALUE_INT64, .integer = 0},
                        1) == DM_OK);
  until(&h.unhandled, globals + 1, 1);
  until(&h.replies, n + 2, 1);
  CHECK(!h.last_code && h.last_id == 177 && h.integer == 30 && !h.errors &&
        !h.closed);
  puts(
      "PASS global exceptions text/stack Timer Future microtask root-port "
      "recovery handled-zone bounded-diagnostics and pending requests");

  DmValue v = {.kind = DM_VALUE_INT64, .integer = 10000};
  n = h.replies;
  CHECK(dm_session_send(s, 20, "delayed", &v, 1) == DM_OK);
  CHECK(dm_session_send(s, 20, "delayed", &v, 1) == DM_INVALID_ARGUMENT);
  CHECK(dm_session_send(s, 21, "delayed", &v, 1) == DM_OK);
  CHECK(dm_session_send(s, 22, "delayed", &v, 1) == DM_BACKPRESSURE);
  finish(s, ex);
  CHECK(h.replies == n + 2 && h.last_code == DM_CLOSED);
  puts(
      "PASS duplicate IDs backpressure exactly-once cancellation CLOSED-last "
      "stale-token");

  reset();
  ex = executor();
  s = open_session(ex);
  call(s, 30, "triple", (DmValue){.kind = DM_VALUE_INT64, .integer = -5});
  CHECK(!h.last_code && h.integer == -15);
  finish(s, ex);
  puts("PASS close and reopen same program with new executor");

  reset();
  ex = executor();
  s = open_session(ex);
  pthread_mutex_lock(&h.lock);
  h.session = s;
  h.close_on_unhandled = 1;
  pthread_mutex_unlock(&h.lock);
  call(s, 31, "triggerUnhandled", dm_value_int64(0));
  CHECK(!h.last_code);
  until(&h.closed, 1, 1);
  CHECK(h.unhandled == 1 && !h.errors);
  finish(s, ex);
  puts("PASS host may close session from global exception callback");

  reset();
  ex = executor();
  s = open_session(ex);
  pthread_t other_thread;
  CHECK(pthread_create(&other_thread, NULL, pump_on_other_thread, NULL) == 0);
  CHECK(pthread_join(other_thread, NULL) == 0);
  until(&h.closed, 1, 1);
  CHECK(h.errors == 1 && h.error_code == DM_CONFIGURATION_CONFLICT);
  finish(s, ex);
  puts("PASS live isolate rejects migration and closes on original thread");

  reset();
  ex = executor();
  o = options(ex);
  o.startup_timeout_ms = 30;
  CHECK(dm_session_open(&o, event, &h, &s) == DM_OK);
  CHECK(dm_session_send(s, 1, "triple", &v, 1) == DM_NOT_READY);
  until(&h.closed, 1, 0);
  CHECK(h.errors == 1 && h.error_code == DM_TIMEOUT && !h.ready);
  finish(s, ex);
  puts("PASS unpumped executor startup timeout");

  reset();
  ex = executor();
  h.wrong_thread = 1;
  o = options(ex);
  CHECK(dm_session_open(&o, event, &h, &s) == DM_OK);
  until(&h.closed, 1, 1);
  CHECK(h.errors == 1 && h.error_code == DM_CONFIGURATION_CONFLICT);
  finish(s, ex);
  puts("PASS wrong executor thread rejection");
  CHECK(dm_runtime_shutdown() == DM_OK);
  CHECK(dm_runtime_shutdown() == DM_OK);
  ex = executor();
  o = options(ex);
  CHECK(dm_session_open(&o, event, &h, &s) == DM_CONFIGURATION_CONFLICT);
  dm_executor_release(ex);
  puts("PASS irreversible VM shutdown and joined workers");
  puts("DM_C_SDK_CHECKS=0");
  return 0;
}

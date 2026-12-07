// Test-only N-API launcher. Each case runs in a fresh application process.
#include <dlfcn.h>
#include <hilog/log.h>
#include <napi/native_api.h>
#include <poll.h>
#include <pthread.h>
#include <unistd.h>

#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>

struct Test {
  napi_async_work work;
  napi_deferred promise;
  char name[64];
  char cache[4096];
  int result = -1;
};

struct Output {
  int fd;
  std::atomic<bool> done{false};
};

static void* ReadOutput(void* context) {
  auto* output = static_cast<Output*>(context);
  char line[2048];
  size_t used = 0;
  for (;;) {
    struct pollfd fd = {output->fd, POLLIN, 0};
    const int available = poll(&fd, 1, 100);
    if (!available && output->done.load()) {
      break;
    }
    if (available <= 0) {
      continue;
    }
    char buffer[1024];
    const ssize_t size = read(output->fd, buffer, sizeof(buffer));
    if (size <= 0) {
      break;
    }
    for (ssize_t i = 0; i < size; i++) {
      if (buffer[i] == '\n' || used == sizeof(line) - 1) {
        line[used] = 0;
        OH_LOG_Print(LOG_APP, LOG_INFO, 0, "DmOhosTest", "%{public}s", line);
        used = 0;
      }
      if (buffer[i] != '\n' && buffer[i] != '\r') {
        line[used++] = buffer[i];
      }
    }
  }
  if (used) {
    line[used] = 0;
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, "DmOhosTest", "%{public}s", line);
  }
  close(output->fd);
  return nullptr;
}

static void Execute(napi_env, void* context) {
  auto* test = static_cast<Test*>(context);
  const bool service = !strcmp(test->name, "profile-service");
  const bool ffi = strstr(test->name, "-ffi") != nullptr;
  const bool extension = strstr(test->name, "-extension-") != nullptr;
  int stage = 0, assets = 0;
  const char* library = nullptr;
  if (!strcmp(test->name, "release-api")) {
    library = "libdm_release_api.so";
  }
  if (!strcmp(test->name, "release-ffi")) {
    library = "libdm_release_ffi.so";
  }
  if (!strcmp(test->name, "profile-api") || service) {
    library = "libdm_profile_api.so";
  }
  if (!strcmp(test->name, "profile-ffi")) {
    library = "libdm_profile_ffi.so";
  }
  if (extension) {
    int end = 0;
    if (sscanf(test->name, "release-extension-%d-%d%n", &stage, &assets,
               &end) == 2 &&
        test->name[end] == '\0') {
      library = "libdm_release_extension.so";
    } else if (sscanf(test->name, "profile-extension-%d-%d%n", &stage, &assets,
                      &end) == 2 &&
               test->name[end] == '\0') {
      library = "libdm_profile_extension.so";
    }
    if (stage < 0 || stage > 3 || assets < 0 || assets > 2) {
      return;
    }
  }
  if (!library) {
    return;
  }
  setenv("TMPDIR", test->cache, 1);
  char identity[128] = {0};
  FILE* security = fopen("/proc/self/attr/current", "r");
  if (security) {
    fgets(identity, sizeof(identity), security);
    fclose(security);
  }
  OH_LOG_Print(LOG_APP, LOG_INFO, 0, "DmOhosTest",
               "uid=%{public}d context=%{public}s", getuid(), identity);
  void* image = dlopen(library, RTLD_NOW | RTLD_GLOBAL);
  if (!image) {
    OH_LOG_Print(LOG_APP, LOG_ERROR, 0, "DmOhosTest", "dlopen: %{public}s",
                 dlerror());
    return;
  }
  void* entry = dlsym(image, "main");
  if (!entry) {
    return;
  }
  int channel[2];
  if (pipe(channel)) {
    return;
  }
  fflush(nullptr);
  const int output = dup(STDOUT_FILENO), error = dup(STDERR_FILENO);
  pthread_t reader;
  Output capture{channel[0]};
  if (output < 0 || error < 0 ||
      pthread_create(&reader, nullptr, ReadOutput, &capture)) {
    close(channel[0]);
    close(channel[1]);
    if (output >= 0) {
      close(output);
    }
    if (error >= 0) {
      close(error);
    }
    return;
  }
  dup2(channel[1], STDOUT_FILENO);
  dup2(channel[1], STDERR_FILENO);
  close(channel[1]);
  if (extension) {
    char executable[] = "dm-extension-test", stage_arg[8], assets_arg[8];
    snprintf(stage_arg, sizeof(stage_arg), "%d", stage);
    snprintf(assets_arg, sizeof(assets_arg), "%d", assets);
    char* argv[] = {executable, stage_arg, assets_arg, nullptr};
    test->result = reinterpret_cast<int (*)(int, char**)>(entry)(3, argv);
  } else if (ffi) {
    test->result = reinterpret_cast<int (*)(void)>(entry)();
  } else {
    char executable[] = "dm-ohos-test", option[] = "--service";
    char* argv[] = {executable, option, nullptr};
    test->result =
        reinterpret_cast<int (*)(int, char**)>(entry)(service ? 2 : 1, argv);
  }
  fflush(nullptr);
  dup2(output, STDOUT_FILENO);
  dup2(error, STDERR_FILENO);
  close(output);
  close(error);
  capture.done.store(true);
  pthread_join(reader, nullptr);

  // The VM owns process-lifetime threads. Keep the DSO mapped until force-stop.
}

static void Complete(napi_env env, napi_status status, void* context) {
  auto* test = static_cast<Test*>(context);
  napi_value code;
  napi_create_int32(env, status == napi_ok ? test->result : -1, &code);
  napi_resolve_deferred(env, test->promise, code);
  napi_delete_async_work(env, test->work);
  delete test;
}

static napi_value Run(napi_env env, napi_callback_info info) {
  napi_value args[2], promise, name;
  size_t count = 2, written = 0;
  napi_get_cb_info(env, info, &count, args, nullptr, nullptr);
  if (count != 2) {
    napi_throw_type_error(env, nullptr, "Expected case and cache directory");
    return nullptr;
  }
  auto* test = new Test();
  napi_get_value_string_utf8(env, args[0], test->name, sizeof(test->name),
                             &written);
  napi_get_value_string_utf8(env, args[1], test->cache, sizeof(test->cache),
                             &written);
  napi_create_promise(env, &test->promise, &promise);
  napi_create_string_utf8(env, "DmOhosTest", NAPI_AUTO_LENGTH, &name);
  napi_create_async_work(env, nullptr, name, Execute, Complete, test,
                         &test->work);
  napi_queue_async_work(env, test->work);
  return promise;
}

static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor method = {"run",   nullptr, Run,          nullptr,
                                     nullptr, nullptr, napi_default, nullptr};
  napi_define_properties(env, exports, 1, &method);
  return exports;
}

static napi_module module = {1,       0,        nullptr, Init, "dm_ohos_test",
                             nullptr, {nullptr}};

extern "C" __attribute__((constructor)) void RegisterDmOhosTest() {
  napi_module_register(&module);
}

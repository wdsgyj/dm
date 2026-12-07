// Acceptance host only: no JNI or Java wrapper is part of the SDK product.
#include <android/log.h>
#include <android/native_activity.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
extern int dm_checks_main(void);

static void* run_checks(void* context) {
  char* directory = context;
  char path[4096];
  snprintf(path, sizeof(path), "%s/checks.log", directory);
  freopen(path, "w", stdout);
  setvbuf(stdout, NULL, _IONBF, 0);
  int result = dm_checks_main();
  snprintf(path, sizeof(path), "%s/result.txt", directory);
  FILE* output = fopen(path, "w");
  if (output) {
    fprintf(output, "DM_APP_CHECKS=%d\n", result);
    fclose(output);
  }
  __android_log_print(ANDROID_LOG_INFO, "DartMobileChecks", "DM_APP_CHECKS=%d",
                      result);
  free(directory);
  return NULL;
}

__attribute__((visibility("default"))) void ANativeActivity_onCreate(
    ANativeActivity* activity, void* state, size_t state_size) {
  (void)state;
  (void)state_size;
  pthread_t thread;
  char* path = strdup(activity->internalDataPath);
  if (!path || pthread_create(&thread, NULL, run_checks, path)) {
    abort();
  }
  pthread_detach(thread);
}

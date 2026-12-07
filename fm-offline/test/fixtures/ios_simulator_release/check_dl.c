#include "dart_api_dl.h"
#include <dlfcn.h>
#include <stdio.h>

// This test helper belongs to the application, not to the Engine or dm runtime.
__attribute__((visibility("default"), used))
intptr_t FMCheckDartDL(void* data, Dart_Port port) {
  if (dlsym(RTLD_DEFAULT, "Dart_Initialize") != NULL ||
      dlsym(RTLD_DEFAULT, "Dart_PostInteger") != NULL) return 1;
  if (Dart_InitializeApiDL(data) != 0) return 2;
#define CHECK_DL(name, result, arguments) if (name##_DL == NULL) return 5;
  DART_API_ALL_DL_SYMBOLS(CHECK_DL)
#undef CHECK_DL
  if (Dart_CurrentIsolate_DL() == NULL) return 3;
  if (!Dart_PostInteger_DL(port, 427)) return 4;
  fprintf(stderr, "FM_SIM_RELEASE_DL_POSTED\n");
  return 0;
}

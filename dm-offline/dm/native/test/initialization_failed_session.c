// Exercise the process lifecycle through the public C API after failed startup.
#include <stdio.h>

#define _POSIX_C_SOURCE 200809L
#include "../runtime/core/include/internal/dm_session.h"

static int configurations;
static int deferred_shutdowns;

static DmStatus configure_failure(const DmRuntimeOptions* original) {
  DmRuntimeOptions options = *original;
  const char* flags[] = {"--dm-invalid-initialization-flag"};
  options.vm_flags = flags;
  options.vm_flag_count = 1;
  DmStatus status = dm_runtime_configure(&options);
  ++configurations;
  if (configurations == 1) {
    return status;
  }
  // Configuration is frozen after a failed first VM attempt. Continue with
  // that existing configuration to exercise another session's cached failure.
  return status == DM_CONFIGURATION_CONFLICT ? DM_OK : DM_DART_ERROR;
}

static int defer_shutdown(void) {
  ++deferred_shutdowns;
  return DM_OK;
}

#define dm_runtime_configure configure_failure
#define dm_runtime_shutdown defer_shutdown
#define main failed_session_main
#include "main_host.c"
#undef main
#undef dm_runtime_shutdown
#undef dm_runtime_configure

int main(int argc, char** argv) {
  for (int attempt = 0; attempt < 2; ++attempt) {
    if (failed_session_main(argc, argv) != 1) {
      return 10;
    }
    // The host observed CLOSED under the same lock; no more events can follow.
    pthread_mutex_lock(&lock);
    closed = failed = 0;
    token = 0;
    pthread_mutex_unlock(&lock);
  }
  if (configurations != 2 || deferred_shutdowns != 2) {
    return 11;
  }
  if (dm_runtime_shutdown() != DM_OK || dm_runtime_shutdown() != DM_OK) {
    return 12;
  }
  DmRuntimeOptions options = dm_runtime_options_init();
  if (dm_runtime_configure(&options) != DM_CONFIGURATION_CONFLICT) {
    return 13;
  }
  puts("FAILED_SESSION_TERMINAL_OK");
  return 0;
}

#define _POSIX_C_SOURCE 200809L
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../runtime/core/include/internal/dm_session.h"

static void custom_pipe(int signo) {
  (void)signo;
}

static DmStatus configure_identity(const DmRuntimeOptions* original) {
  DmRuntimeOptions options = *original;
  options.executable = "dm-embedded-identity";
  options.resolved_executable = "/dm/embedded/resolved";
  return dm_runtime_configure(&options);
}

#define dm_runtime_configure configure_identity
#define main dm_test_host_main
#include "main_host.c"
#undef main
#undef dm_runtime_configure
#ifndef DM_INITIALIZATION_HOST_ENTRY
#define DM_INITIALIZATION_HOST_ENTRY main
#endif
int DM_INITIALIZATION_HOST_ENTRY(int argc, char** argv) {
  if (getenv("DM_TEST_CUSTOM_PIPE")) {
    signal(SIGPIPE, custom_pipe);
  }
  int result = dm_test_host_main(argc, argv);
  struct sigaction action;
  sigaction(SIGPIPE, NULL, &action);
  if (getenv("DM_TEST_CUSTOM_PIPE") && action.sa_handler != custom_pipe) {
    return 80;
  }
  sigset_t mask;
  pthread_sigmask(SIG_SETMASK, NULL, &mask);
  if (!sigismember(&mask, SIGTTOU)) {
    return 81;
  }
  if (dm_runtime_shutdown() != DM_OK) {
    return 82;
  }
  if (!result) {
    fprintf(stderr, "HOST_SHUTDOWN_OK\n");
  }
  return result;
}

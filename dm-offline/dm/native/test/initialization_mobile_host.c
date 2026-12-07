// Give each child process a controlled signal/mask/pipe state; adb/simctl may
// otherwise inherit SIG_IGN and conceal a missing runtime initialization step.
#define _POSIX_C_SOURCE 200809L
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#ifdef DM_TEST_STANDALONE
#include "../runtime/core/include/internal/dm_session.h"

// ArchiveEmitter deliberately omits process-exit permission. This test-owned
// descriptor grants it only to the standalone host, matching ExecutableEmitter;
// the original archive and the embedded-host descriptor stay unchanged.
static const DmProgram* standalone_program(void) {
  static DmProgram program;
  program = *dm_program_get();
  program.flags |= DM_PROGRAM_STANDALONE;
  return &program;
}

#define dm_program_get standalone_program
#define main dm_mobile_host_main
#include "../runtime/tools/standalone.c"
#undef main
#undef dm_program_get
#else
#define DM_INITIALIZATION_HOST_ENTRY dm_mobile_host_main
#include "initialization_host.c"
#endif

int main(int argc, char** argv) {
  if (signal(SIGPIPE, SIG_DFL) == SIG_ERR) {
    return 90;
  }
  sigset_t mask;
  sigemptyset(&mask);
  sigaddset(&mask, SIGTTOU);
  if (pthread_sigmask(SIG_UNBLOCK, &mask, NULL)) {
    return 91;
  }
  int saved = -1;
  if (getenv("DM_TEST_CLOSED_PIPE")) {
    int descriptors[2];
    saved = dup(STDOUT_FILENO);
    if (saved < 0 || pipe(descriptors)) {
      return 92;
    }
    close(descriptors[0]);
    if (dup2(descriptors[1], STDOUT_FILENO) < 0) {
      return 93;
    }
    close(descriptors[1]);
  }
  int result = dm_mobile_host_main(argc, argv);
  if (saved >= 0) {
    fflush(stdout);
    if (dup2(saved, STDOUT_FILENO) < 0) {
      return 94;
    }
    close(saved);
    clearerr(stdout);
  }
  struct sigaction action;
  if (sigaction(SIGPIPE, NULL, &action)) {
    return 95;
  }
  if (!getenv("DM_TEST_CUSTOM_PIPE") && action.sa_handler != SIG_IGN) {
    return 96;
  }
  if (pthread_sigmask(SIG_SETMASK, NULL, &mask) ||
      !sigismember(&mask, SIGTTOU)) {
    return 97;
  }
  if (!result) {
    fprintf(stderr, "MOBILE_HOST_SHUTDOWN_OK\n");
  }
  return result;
}

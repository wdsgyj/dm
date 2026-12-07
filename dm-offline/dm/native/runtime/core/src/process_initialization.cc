#include "process_initialization.h"

#include <pthread.h>
#include <signal.h>

#include <cerrno>
#include <cstring>

namespace dm::dart_adapter {

bool InitializeProcessSignals(std::string* failure) {
  // Match Platform::Initialize(false), without replacing a host's handler or
  // installing crash handlers. Call before creating any VM/IO worker threads.
  struct sigaction previous{};
  if (sigaction(SIGPIPE, nullptr, &previous) != 0) {
    *failure = std::string("Query SIGPIPE: ") + std::strerror(errno);
    return false;
  }
  const bool change_pipe = previous.sa_handler == SIG_DFL;
  if (change_pipe) {
    struct sigaction ignore{};
    ignore.sa_handler = SIG_IGN;
    sigemptyset(&ignore.sa_mask);
    if (sigaction(SIGPIPE, &ignore, nullptr) != 0) {
      *failure = std::string("Ignore SIGPIPE: ") + std::strerror(errno);
      return false;
    }
  }
  sigset_t mask;
  sigemptyset(&mask);
  sigaddset(&mask, SIGTTOU);
  const int error = pthread_sigmask(SIG_BLOCK, &mask, nullptr);
  if (error) {
    if (change_pipe) {
      sigaction(SIGPIPE, &previous, nullptr);
    }
    *failure = std::string("Block SIGTTOU: ") + std::strerror(error);
    return false;
  }
  return true;
}

}  // namespace dm::dart_adapter

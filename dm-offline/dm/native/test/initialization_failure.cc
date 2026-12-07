#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>

#include "dart_adapter.h"
#include "include/dart_embedder_api.h"
#include "include/dart_tools_api.h"

static int vm_cleanups, io_cleanups;
static bool fail_first_cleanup;

extern "C" char* dm_test_stream_callbacks(Dart_ServiceStreamListenCallback,
                                          Dart_ServiceStreamCancelCallback) {
  return strdup("injected post-VM failure");
}

extern "C" char* dm_test_vm_cleanup() {
  ++vm_cleanups;
  if (io_cleanups) {
    std::abort();
  }
  if (fail_first_cleanup && vm_cleanups == 1) {
    return strdup("injected VM cleanup failure");
  }
  return Dart_Cleanup();
}

void dm_test_io_cleanup() {
  ++io_cleanups;
  dart::embedder::Cleanup();
}

int main(int argc, char** argv) {
  const bool invalid_flags = argc > 1 && !std::strcmp(argv[1], "invalid-flags");
  fail_first_cleanup = argc > 1 && !std::strcmp(argv[1], "cleanup-failure");
  if (invalid_flags) {
    auto options = dm_runtime_options_init();
    const char* flags[] = {"--dm-invalid-initialization-flag"};
    options.vm_flags = flags;
    options.vm_flag_count = 1;
    if (dm::dart_adapter::ConfigureRuntime(options) != DM_OK) {
      return 1;
    }
  }
  std::string failure;
  if (dm::dart_adapter::Initialize(&failure, nullptr, nullptr)) {
    return 2;
  }
  if (fail_first_cleanup) {
    if (failure !=
            "injected post-VM failure; rollback: injected VM cleanup failure" ||
        vm_cleanups != 1 || io_cleanups != 0) {
      return 7;
    }
    // The adapter retains the live VM and IO stage on cleanup failure. This
    // test alone retries adapter cleanup to release its real VM; public runtime
    // shutdown remains terminal and returns its first result without retrying.
    if (!dm::dart_adapter::Cleanup(&failure) || vm_cleanups != 2 ||
        io_cleanups != 1) {
      return 8;
    }
    if (!dm::dart_adapter::Cleanup(&failure) || vm_cleanups != 2 ||
        io_cleanups != 1) {
      return 9;
    }
    puts("VM_CLEANUP_FAILURE_RETAINED_IO_OK");
    return 0;
  }
  if (!invalid_flags && failure != "injected post-VM failure") {
    return 3;
  }
  if (vm_cleanups != (invalid_flags ? 0 : 1) || io_cleanups != 1) {
    return 4;
  }
  // Failed initialization has already rolled back; cleanup is idempotent.
  if (!dm::dart_adapter::Cleanup(&failure)) {
    return 5;
  }
  if (vm_cleanups != (invalid_flags ? 0 : 1) || io_cleanups != 1) {
    return 6;
  }
  puts(invalid_flags ? "PRE_VM_ROLLBACK_OK" : "POST_VM_ROLLBACK_OK");
}

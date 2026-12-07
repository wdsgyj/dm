#include <cstdio>

#include "../runtime/core/include/internal/dm_session.h"

int main() {
  // Shutdown is terminal even if the first session/VM was never started.
  if (dm_runtime_shutdown() != DM_OK || dm_runtime_shutdown() != DM_OK) {
    return 1;
  }
  auto options = dm_runtime_options_init();
  if (dm_runtime_configure(&options) != DM_CONFIGURATION_CONFLICT) {
    return 2;
  }
  if (dm_service_configure(0) != DM_CONFIGURATION_CONFLICT) {
    return 3;
  }
  puts("SHUTDOWN_TERMINAL_OK");
}

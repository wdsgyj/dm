#include <atomic>
#include <chrono>
#include <cstdio>

#include "task_runner.h"

int main() {
  std::atomic<int> called{0};
  dm::TaskRunner callbacks, watchdogs;
  for (int i = 0; i < 100; ++i) {
    callbacks.Post([&] { ++called; });
  }
  watchdogs.Post([&] { called = -1000; }, 60000);
  const auto start = std::chrono::steady_clock::now();
  watchdogs.Stop(false);
  callbacks.Stop(true);
  callbacks.Stop(true);
  callbacks.Post([&] { called = -2000; });
  if (called != 100 ||
      std::chrono::steady_clock::now() - start > std::chrono::seconds(3)) {
    return 1;
  }
  puts("TASK_RUNNERS_JOINED_OK");
}

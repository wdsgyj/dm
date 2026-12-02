#pragma once
#include <chrono>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <queue>
#include <thread>
#include <vector>
namespace dm {
// Process-lifetime workers, deliberately not joined or destroyed at VM exit.
// Separate watchdog/callback workers keep host callbacks out of startup timing.
class TaskRunner {
 public:
  TaskRunner();
  void Post(std::function<void()> task, unsigned delay_ms = 0);
 private:
  struct Item {
    std::chrono::steady_clock::time_point due;
    uint64_t sequence;
    std::function<void()> task;
    bool operator<(const Item& rhs) const {
      return due == rhs.due ? sequence > rhs.sequence : due > rhs.due;
    }
  };
  void Run();
  std::mutex lock_;
  std::condition_variable changed_;
  uint64_t sequence_ = 0;
  std::priority_queue<Item> tasks_;
};
TaskRunner& Callbacks();
TaskRunner& Watchdogs();
} // namespace dm

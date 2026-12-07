#pragma once

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <queue>
#include <thread>
#include <vector>

namespace dm {

// Separate watchdog/callback workers keep host callbacks out of startup timing.
class TaskRunner {
 public:

  TaskRunner();

  void Post(std::function<void()> task, unsigned delay_ms = 0);

  bool IsCurrent() const;

  // Stop from a host thread. Drain immediate callbacks; cancel delayed timers.
  void Stop(bool drain);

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
  bool stopping_ = false;
  std::priority_queue<Item> tasks_;
  std::thread worker_;
  const std::thread::id worker_id_;
  std::atomic<bool> joined_{false};
};

TaskRunner& Callbacks();

TaskRunner& Watchdogs();

}  // namespace dm

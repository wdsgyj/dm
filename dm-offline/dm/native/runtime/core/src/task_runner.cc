#include "task_runner.h"

namespace dm {

TaskRunner::TaskRunner()
    : worker_([this] { Run(); }), worker_id_(worker_.get_id()) {}

bool TaskRunner::IsCurrent() const {
  return !joined_.load() && worker_id_ == std::this_thread::get_id();
}

void TaskRunner::Stop(bool drain) {
  std::priority_queue<Item> discarded;
  {
    std::lock_guard<std::mutex> guard(lock_);
    stopping_ = true;
    if (!drain) {
      discarded.swap(tasks_);
    }
    changed_.notify_one();
  }
  if (worker_.joinable()) {
    worker_.join();
  }
  joined_ = true;
}

void TaskRunner::Post(std::function<void()> task, unsigned delay_ms) {
  std::lock_guard<std::mutex> guard(lock_);
  if (stopping_) {
    return;
  }
  tasks_.push(
      {std::chrono::steady_clock::now() + std::chrono::milliseconds(delay_ms),
       sequence_++, std::move(task)});
  changed_.notify_one();
}

void TaskRunner::Run() {
  std::unique_lock<std::mutex> guard(lock_);
  for (;;) {
    if (stopping_ && tasks_.empty()) {
      return;
    }
    if (tasks_.empty()) {
      changed_.wait(guard);
      continue;
    }
    auto now = std::chrono::steady_clock::now();
    const auto deadline = tasks_.top().due;
    if (deadline > now) {
      changed_.wait_until(guard, deadline);
      continue;
    }
    auto task = tasks_.top().task;
    tasks_.pop();
    guard.unlock();
    task();
    guard.lock();
  }
}

TaskRunner& Callbacks() {
  static auto* runner = new TaskRunner;
  return *runner;
}

TaskRunner& Watchdogs() {
  static auto* runner = new TaskRunner;
  return *runner;
}

}  // namespace dm

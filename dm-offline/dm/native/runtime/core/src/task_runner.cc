#include "task_runner.h"
namespace dm {
TaskRunner::TaskRunner() { std::thread([this] { Run(); }).detach(); }
void TaskRunner::Post(std::function<void()> task, unsigned delay_ms) {
  std::lock_guard<std::mutex> guard(lock_);
  tasks_.push({std::chrono::steady_clock::now() + std::chrono::milliseconds(delay_ms),
               sequence_++, std::move(task)});
  changed_.notify_one();
}
void TaskRunner::Run() {
  std::unique_lock<std::mutex> guard(lock_);
  for (;;) {
    if (tasks_.empty()) { changed_.wait(guard); continue; }
    auto now = std::chrono::steady_clock::now();
    const auto deadline = tasks_.top().due;
    if (deadline > now) { changed_.wait_until(guard, deadline); continue; }
    auto task = tasks_.top().task;
    tasks_.pop();
    guard.unlock();
    task();
    guard.lock();
  }
}
TaskRunner& Callbacks() { static auto* runner = new TaskRunner; return *runner; }
TaskRunner& Watchdogs() { static auto* runner = new TaskRunner; return *runner; }
} // namespace dm

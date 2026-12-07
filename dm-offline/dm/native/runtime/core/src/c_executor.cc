#include <mutex>
#include <unordered_map>

#include "host_executor.h"

namespace {

std::mutex registry_lock;
uint64_t next_token = 1;

struct Task {
  std::function<void()> call;
};

std::unordered_map<uint64_t, Task> registry;

class Executor final : public dm::HostExecutor {
 public:

  explicit Executor(const DmExecutorOptions& options) : options_(options) {
    if (options_.retain) {
      options_.retain(options_.context);
    }
  }

  ~Executor() override {
    Unbind();
    if (options_.release) {
      options_.release(options_.context);
    }
  }

  bool Bind(std::function<void()> task) override {
    std::lock_guard<std::mutex> guard(lock_);
    if (bound_) {
      return false;
    }
    bound_ = true;
    std::lock_guard<std::mutex> registry_guard(registry_lock);
    token_ = next_token++;
    registry.emplace(token_, Task{std::move(task)});
    return true;
  }

  void Signal() override {
    std::lock_guard<std::mutex> guard(lock_);
    if (token_) {
      (void)options_.wake(options_.context, token_);
    }
  }

  void Unbind() override {
    std::lock_guard<std::mutex> guard(lock_);
    if (!token_) {
      return;
    }
    std::lock_guard<std::mutex> registry_guard(registry_lock);
    registry.erase(token_);
    token_ = 0;
  }

  bool IsCurrent() override {
    return options_.is_current(options_.context) == 1;
  }

 private:

  DmExecutorOptions options_;
  std::mutex lock_;
  uint64_t token_ = 0;
  bool bound_ = false;
};

}  // namespace

extern "C" DmStatus dm_executor_create(const DmExecutorOptions* options,
                                       DmExecutor** out) {
  if (out) {
    *out = nullptr;
  }
  if (!out || !options || options->struct_size != sizeof(*options) ||
      options->abi_version != DM_ABI_VERSION || !options->wake ||
      !options->is_current || bool(options->retain) != bool(options->release)) {
    return DM_INVALID_ARGUMENT;
  }
  *out = new DmExecutor{std::make_shared<Executor>(*options)};
  return DM_OK;
}

extern "C" void dm_executor_pump(uint64_t token) {
  std::function<void()> task;
  {
    std::lock_guard<std::mutex> guard(registry_lock);
    auto found = registry.find(token);
    if (found != registry.end()) {
      task = found->second.call;
    }
  }
  if (task) {
    task();
  }
}

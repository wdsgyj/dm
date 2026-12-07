#pragma once

#include <functional>
#include <memory>

#include "internal/dm_session.h"

namespace dm {

// Internal adapter contract, not a stable plugin ABI. One executor per session.
// Bind never invokes the task. Signal coalesces wakeups and never invokes
// inline. Unbind is thread safe, idempotent, nonblocking, and suppresses future
// work; a task already copied by the adapter may finish after Unbind, retaining
// itself. Core calls Signal/Unbind under its session lock: adapters must not
// wait for that task, call user callbacks inline, or stop the host's event
// loop.
class HostExecutor {
 public:

  virtual ~HostExecutor() = default;

  virtual bool Bind(std::function<void()> task) = 0;

  virtual void Signal() = 0;

  virtual void Unbind() = 0;

  virtual bool IsCurrent() = 0;
};

}  // namespace dm

struct DmExecutor {
  std::shared_ptr<dm::HostExecutor> value;
};

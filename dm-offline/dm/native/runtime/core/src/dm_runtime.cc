#include "dm_runtime.h"

#include <algorithm>
#include <atomic>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "dart_adapter.h"
#include "host_executor.h"
#include "include/dart_api.h"
#include "include/dart_native_api.h"
#include "task_runner.h"

namespace {

struct Session;

std::mutex manager_lock;
std::weak_ptr<Session> active_session;

const uint8_t* process_data = nullptr;
const uint8_t* process_text = nullptr;
std::string process_build;

// VM initialization is serialized by the active-session reservation. Never
// reinitialize a VM or call Dart_Cleanup from a public session operation.
// Session reservation serializes initialization. manager_lock protects public
// configuration/shutdown checks; shutdown_lock serializes final cleanup.
// A failed first attempt is terminal for initialization, but may be shut down.
enum class VMPhase { not_started, initialization_failed, running, shutdown };

VMPhase vm_phase = VMPhase::not_started;
std::mutex shutdown_lock;
int32_t shutdown_status = DM_OK;
std::string vm_failure;

std::mutex registry_lock;
std::unordered_map<Dart_Isolate, std::weak_ptr<Session>> registry;
thread_local Session* current_session = nullptr;

struct OwnedValue {
  int32_t kind = DM_VALUE_NULL;
  int64_t integer = 0;
  double real = 0;
  std::vector<uint8_t> bytes;

  OwnedValue() = default;

  OwnedValue(int64_t value) : kind(DM_VALUE_INT64), integer(value) {}

  DmValue View() const {
    return {kind, 0, integer, real, bytes.data(), bytes.size()};
  }

  static bool Copy(const DmValue* input, OwnedValue* out) {
    if (!input || input->reserved || input->kind < DM_VALUE_NULL ||
        input->kind > DM_VALUE_BYTES) {
      return false;
    }
    if (input->kind == DM_VALUE_BOOL && input->integer != 0 &&
        input->integer != 1) {
      return false;
    }
    if (input->kind >= DM_VALUE_UTF8 &&
        (input->size > DM_MAX_PAYLOAD_BYTES || (input->size && !input->data))) {
      return false;
    }
    out->kind = input->kind;
    out->integer = input->integer;
    out->real = input->real;
    if (input->kind >= DM_VALUE_UTF8 && input->size) {
      out->bytes.assign(input->data, input->data + input->size);
    }
    return true;
  }
};

struct Command {
  int64_t id;
  std::string route;
  std::vector<OwnedValue> arguments;
};

enum class Phase { created, starting, ready, closing, closed };

struct Session : std::enable_shared_from_this<Session> {
  std::mutex lock;
  Phase phase = Phase::created;
  bool closing = false;
  bool startup_error = false;
  bool owner_set = false;
  bool performing = false;
  bool idle_reported = false;
  bool standalone = false;
  bool main_entry = false;

  uint32_t behavior_flags = 0;
  std::string script_uri = "data:application/vnd.dm,embedded", packages_uri;
  std::vector<std::string> startup_arguments;
  std::shared_ptr<dm::dart_adapter::GroupState> group;

  int termination_code = DM_CLOSED;
  std::string termination_message = "Session closed";

  std::thread::id owner;
  std::shared_ptr<dm::HostExecutor> executor;
  const uint8_t* data;
  const uint8_t* text;
  std::string build;
  uint32_t max_pending;

  DmEventCallback callback;
  void* context;

  std::deque<Command> commands;
  std::unordered_set<int64_t> requests;
  uint64_t notifications = 0;

  // Below are exclusively accessed on the selected loop's thread.
  Dart_Isolate isolate = nullptr;
  Dart_PersistentHandle isolate_library = nullptr;
  Dart_PersistentHandle drain_name = nullptr;
  Dart_Port port = ILLEGAL_PORT;

  // Caller holds lock; callback scheduling order is the event ordering.
  void Emit(int event, int64_t id, int code, OwnedValue value,
            std::string message = {}, std::string stack = {}) {
    auto self = shared_from_this();
    dm::Callbacks().Post([self, event, id, code, value,
                          message = std::move(message),
                          stack = std::move(stack)] {
      DmEvent result{event,           code,         id, value.View(),
                     message.c_str(), stack.c_str()};
      self->callback(self->context, &result);
    });
  }

  void Signal() {
    executor->Signal();
  }

  static std::string ExceptionText(Dart_Handle value, const char* fallback) {
    if (Dart_IsNull(value)) {
      return fallback;
    }
    auto string = Dart_ToString(value);
    if (Dart_IsError(string)) {
      return fallback;
    }
    const char* text = nullptr;
    if (Dart_IsError(Dart_StringToCString(string, &text))) {
      return fallback;
    }
    // Bound the copy retained by queued callbacks, with room for the marker.
    constexpr size_t limit = DM_MAX_PAYLOAD_BYTES - 32;
    std::string result(text, strnlen(text, limit));
    if (result.size() == limit) {
      // Drop any partial final UTF8 code point before appending the marker.
      size_t end = result.size();
      while (end &&
             (static_cast<unsigned char>(result[end - 1]) & 0xc0) == 0x80) {
        --end;
      }
      if (end) {
        --end;
      }
      result.resize(end);
      result += "\n[truncated]";
    }
    return result;
  }

  bool Error(Dart_Handle handle, bool recover_unhandled = false) {
    if (!Dart_IsError(handle)) {
      return false;
    }
    if (recover_unhandled && Dart_IsUnhandledExceptionError(handle) &&
        !Dart_IsFatalError(handle)) {
      auto message = ExceptionText(Dart_ErrorGetException(handle),
                                   "Unhandled Dart exception");
      auto stack = ExceptionText(Dart_ErrorGetStackTrace(handle), "");
      std::lock_guard<std::mutex> guard(lock);
      if (!closing) {
        Emit(DM_EVENT_UNHANDLED_EXCEPTION, 0, DM_DART_ERROR, 0,
             std::move(message), std::move(stack));
        if (behavior_flags & DM_SESSION_CLOSE_ON_ERROR) {
          closing = true;
        }
      }
      return true;
    }
    std::lock_guard<std::mutex> guard(lock);
    if (!startup_error) {
      startup_error = true;
      termination_code = DM_DART_ERROR;
      termination_message = Dart_GetError(handle);
      Emit(DM_EVENT_ERROR, 0, DM_DART_ERROR, 0, Dart_GetError(handle));
    }
    closing = true;
    return true;
  }

  bool InitializeVM() {
    if (vm_phase == VMPhase::running) {
      return true;
    }
    if (vm_phase == VMPhase::not_started) {
      vm_phase = VMPhase::initialization_failed;
      if (dm::dart_adapter::Initialize(&vm_failure, data, text)) {
        vm_phase = VMPhase::running;
      }
    }
    if (vm_phase != VMPhase::running) {
      std::lock_guard<std::mutex> guard(lock);
      if (!startup_error) {
        startup_error = true;
        Emit(DM_EVENT_ERROR, 0, DM_DART_ERROR, 0, vm_failure);
      }
      closing = true;
    }
    return vm_phase == VMPhase::running;
  }

  static void Notify(Dart_Isolate target) {
    // Never dereference an isolate here. The registry yields a lifetime-safe
    // session even if this callback races with unregister/shutdown.
    std::shared_ptr<Session> session;
    {
      std::lock_guard<std::mutex> guard(registry_lock);
      auto found = registry.find(target);
      if (found != registry.end()) {
        session = found->second.lock();
      }
    }
    if (!session) {
      return;
    }
    std::lock_guard<std::mutex> guard(session->lock);
    if (session->closing || session->phase == Phase::closed) {
      return;
    }
    ++session->notifications;  // one handling opportunity per notification
    session->Signal();
  }

  static void Reply(int64_t id, int64_t code, int64_t kind, int64_t integer,
                    double real, const uint8_t* data, intptr_t length,
                    const uint8_t* message, intptr_t message_size,
                    const uint8_t* stack, intptr_t stack_size) {
    auto* s = current_session;
    if (!s || !(s->owner == std::this_thread::get_id())) {
      return;
    }
    OwnedValue owned;
    DmValue input{static_cast<int32_t>(kind),   0, integer, real, data,
                  static_cast<uint64_t>(length)};
    if (kind < 0 || kind > DM_VALUE_BYTES || length < 0 ||
        !OwnedValue::Copy(&input, &owned)) {
      code = DM_DART_ERROR;
      owned = OwnedValue{};
    }
    if (message_size < 0 || stack_size < 0 ||
        message_size > DM_MAX_PAYLOAD_BYTES ||
        stack_size > DM_MAX_PAYLOAD_BYTES || (message_size && !message) ||
        (stack_size && !stack)) {
      code = DM_DART_ERROR;
      message_size = stack_size = 0;
    }
    std::string text =
        message_size
            ? std::string(reinterpret_cast<const char*>(message), message_size)
            : "";
    std::string trace =
        stack_size
            ? std::string(reinterpret_cast<const char*>(stack), stack_size)
            : "";
    std::lock_guard<std::mutex> guard(s->lock);
    if (s->closing || !s->requests.erase(id)) {
      return;
    }
    s->Emit(
        DM_EVENT_REPLY, id,
        code == DM_INVALID_ARGUMENT ? DM_INVALID_ARGUMENT
                                    : (code ? DM_DART_ERROR : DM_OK),
        std::move(owned),
        code == DM_INVALID_ARGUMENT
            ? "Export argument count or type mismatch"
            : (code ? (text.empty() ? "Dart service returned an error" : text)
                    : ""),
        std::move(trace));
  }

  static void Unhandled(const uint8_t* message, intptr_t message_size,
                        const uint8_t* stack, intptr_t stack_size) {
    auto* s = current_session;
    if (!s || s->owner != std::this_thread::get_id()) {
      return;
    }
    if (message_size < 0 || stack_size < 0 ||
        message_size > DM_MAX_PAYLOAD_BYTES ||
        stack_size > DM_MAX_PAYLOAD_BYTES || (message_size && !message) ||
        (stack_size && !stack)) {
      return;
    }
    std::string text =
        message_size
            ? std::string(reinterpret_cast<const char*>(message), message_size)
            : "Unhandled Dart exception";
    std::string trace =
        stack_size
            ? std::string(reinterpret_cast<const char*>(stack), stack_size)
            : "";
    std::lock_guard<std::mutex> guard(s->lock);
    if (!s->closing) {
      s->Emit(DM_EVENT_UNHANDLED_EXCEPTION, 0, DM_DART_ERROR, 0,
              std::move(text), std::move(trace));
      if (s->behavior_flags & DM_SESSION_CLOSE_ON_ERROR) {
        s->closing = true;
        s->Signal();
      }
    }
  }

  void Drain(bool recover_unhandled = false) {
    if (!drain_name) {
      return;
    }
    auto result = dm::dart_adapter::DrainMicrotasks(
        Dart_HandleFromPersistent(isolate_library),
        Dart_HandleFromPersistent(drain_name));

    // Direct Dart_Invoke errors bypass the VM's isolate error listener. After
    // an uncaught microtask, the SDK reschedules remaining microtasks; give the
    // next batch a chance to drain them even without another external message.
    bool retry = recover_unhandled && Dart_IsUnhandledExceptionError(result) &&
                 !Dart_IsFatalError(result);
    Error(result, recover_unhandled);
    if (retry) {
      std::lock_guard<std::mutex> guard(lock);
      if (!closing) {
        ++notifications;
        Signal();
      }
    }
  }

  // Runs with the root isolate and scope entered. Persistent handles are
  // released by ShutdownRootIsolate before shutting down that isolate.
  void StartRootEntry() {
    if (Error(dm::dart_adapter::SetupCoreLibraries(
            standalone, script_uri.c_str(), packages_uri.c_str()))) {
      return;
    }
    auto library =
        Dart_LookupLibrary(Dart_NewStringFromCString("dart:isolate"));
    if (Error(library)) {
      return;
    }
    isolate_library = Dart_NewPersistentHandle(library);
    drain_name = Dart_NewPersistentHandle(
        Dart_NewStringFromCString(dm::dart_adapter::DrainFunctionName()));
    auto core = Dart_LookupLibrary(Dart_NewStringFromCString("dart:core"));
    auto string_type = Dart_GetNonNullableType(
        core, Dart_NewStringFromCString("String"), 0, nullptr);
    auto startup = Dart_NewListOfTypeFilled(
        string_type, Dart_NewStringFromCString(""), startup_arguments.size());
    for (size_t i = 0; i < startup_arguments.size(); ++i) {
      if (Error(Dart_ListSetAt(
              startup, i,
              Dart_NewStringFromCString(startup_arguments[i].c_str())))) {
        break;
      }
    }
    Dart_Handle args[] = {
        Dart_NewInteger(reinterpret_cast<intptr_t>(&Reply)),
        Dart_NewInteger(reinterpret_cast<intptr_t>(&std::malloc)),
        Dart_NewInteger(reinterpret_cast<intptr_t>(&std::free)),
        Dart_NewInteger(reinterpret_cast<intptr_t>(&Unhandled)),
        startup,
    };
    if (main_entry) {
      Error(dm::dart_adapter::StartMain(startup));
    } else {
      auto result =
          Dart_Invoke(Dart_RootLibrary(),
                      Dart_NewStringFromCString("dmBootstrap"), 5, args);
      if (!Error(result)) {
        Error(Dart_IntegerToInt64(result, &port));
      }
      if (port == ILLEGAL_PORT) {
        std::lock_guard<std::mutex> guard(lock);
        if (!startup_error) {
          startup_error = true;
          Emit(DM_EVENT_ERROR, 0, DM_DART_ERROR, 0,
               "Bootstrap returned an invalid request port");
        }
        closing = true;
      }
    }
    Drain();
  }

  void Start() {
    if (!InitializeVM()) {
      return;
    }
    Dart_IsolateFlags flags;
    Dart_IsolateFlagsInitialize(&flags);
    char* error = nullptr;
    group = dm::dart_adapter::NewGroup(standalone, script_uri, packages_uri,
                                       [weak = weak_from_this()] {
                                         if (auto s = weak.lock()) {
                                           s->executor->Signal();
                                         }
                                       });
    isolate = dm::dart_adapter::CreateRoot(group, data, text, &flags, &error);
    if (!isolate) {
      std::lock_guard<std::mutex> guard(lock);
      if (!startup_error) {
        startup_error = true;
        Emit(DM_EVENT_ERROR, 0, DM_DART_ERROR, 0,
             error ? error : "Isolate creation failed");
      }
      closing = true;
      std::free(error);
      return;
    }
    {
      std::lock_guard<std::mutex> guard(registry_lock);
      registry.emplace(isolate, shared_from_this());
    }
    Dart_SetMessageNotifyCallback(Notify);
    Dart_EnterScope();
    StartRootEntry();
    Dart_ExitScope();
    Dart_ExitIsolate();
    if (main_entry || port != ILLEGAL_PORT) {
      char* runnable_error = Dart_IsolateMakeRunnable(isolate);
      if (runnable_error) {
        std::lock_guard<std::mutex> guard(lock);
        startup_error = true;
        closing = true;
        Emit(DM_EVENT_ERROR, 0, DM_DART_ERROR, 0, runnable_error);
        std::free(runnable_error);
      }
    }
    std::lock_guard<std::mutex> guard(lock);
    if (!closing) {
      phase = Phase::ready;
      Emit(DM_EVENT_READY, 0, DM_OK, 0);
    }
  }

  void Post(const Command& command) {
    Dart_CObject id{}, route{}, arguments{}, message{};
    id.type = Dart_CObject_kInt64;
    id.value.as_int64 = command.id;
    route.type = Dart_CObject_kString;
    route.value.as_string = const_cast<char*>(command.route.c_str());
    const size_t count = command.arguments.size();
    std::vector<Dart_CObject> kinds(count), inputs(count);
    std::vector<Dart_CObject*> pairs(count * 2);
    for (size_t i = 0; i < count; ++i) {
      const auto& value = command.arguments[i];
      auto& input = inputs[i];
      kinds[i].type = Dart_CObject_kInt32;
      kinds[i].value.as_int32 = value.kind;
      switch (value.kind) {
        case DM_VALUE_NULL:
          input.type = Dart_CObject_kNull;
          break;
        case DM_VALUE_BOOL:
          input.type = Dart_CObject_kBool;
          input.value.as_bool = value.integer;
          break;
        case DM_VALUE_INT64:
          input.type = Dart_CObject_kInt64;
          input.value.as_int64 = value.integer;
          break;
        case DM_VALUE_DOUBLE:
          input.type = Dart_CObject_kDouble;
          input.value.as_double = value.real;
          break;
        default:
          input.type = Dart_CObject_kTypedData;
          input.value.as_typed_data.type = Dart_TypedData_kUint8;
          input.value.as_typed_data.length = value.bytes.size();
          input.value.as_typed_data.values =
              const_cast<uint8_t*>(value.bytes.data());
      }
      pairs[2 * i] = &kinds[i];
      pairs[2 * i + 1] = &input;
    }
    arguments.type = Dart_CObject_kArray;
    arguments.value.as_array.length = pairs.size();
    arguments.value.as_array.values = pairs.data();
    Dart_CObject* values[] = {&id, &route, &arguments};
    message.type = Dart_CObject_kArray;
    message.value.as_array.length = 3;
    message.value.as_array.values = values;
    if (!Dart_PostCObject(port, &message)) {
      std::lock_guard<std::mutex> guard(lock);
      if (requests.erase(command.id)) {
        Emit(DM_EVENT_REPLY, command.id, DM_DART_ERROR, 0,
             "Request port rejected message");
      }
    }
  }

  // Owner thread only; remove callbacks before invalidating the isolate.
  void ShutdownRootIsolate() {
    if (isolate) {
      {
        std::lock_guard<std::mutex> guard(registry_lock);
        registry.erase(isolate);
      }
      Dart_EnterIsolate(isolate);

      // The pinned VM's kill implementation needs an attached VM thread even
      // though the public API documents no current-isolate requirement.
      dm::dart_adapter::BeginClose(group);
      Dart_SetMessageNotifyCallback(nullptr);
      if (isolate_library) {
        Dart_DeletePersistentHandle(isolate_library);
      }
      if (drain_name) {
        Dart_DeletePersistentHandle(drain_name);
      }
      Dart_ShutdownIsolate();  // ports/IO notifications cannot outlive this
                               // session
      isolate = nullptr;
    }
  }

  void Finish() {
    // Reached only on the bound thread, or for a queued session for which the
    // watchdog won the lock before any Dart work began.
    {
      std::lock_guard<std::mutex> guard(lock);
      if (phase == Phase::closed) {
        return;
      }
      closing = true;
      commands.clear();
      notifications = 0;
    }
    ShutdownRootIsolate();

    // Children may be executing Dart/FFI on VM workers. Yield to the host loop;
    // the final child cleanup callback wakes this executor to finish closure.
    if (!dm::dart_adapter::ChildrenClosed(group)) {
      return;
    }
    group.reset();
    std::lock_guard<std::mutex> guard(lock);
    executor->Unbind();
    for (auto id : requests) {
      Emit(DM_EVENT_REPLY, id, termination_code, 0, termination_message);
    }
    requests.clear();
    phase = Phase::closed;
    {
      std::lock_guard<std::mutex> manager(manager_lock);
      if (auto active = active_session.lock(); active.get() == this) {
        active_session.reset();
      }
    }
    Emit(DM_EVENT_CLOSED, 0, DM_OK, 0);
  }

  void Perform() {
    bool start = false, reject_thread = false;
    {
      std::lock_guard<std::mutex> guard(lock);
      if (phase == Phase::closed || phase == Phase::closing) {
        return;
      }
      if (performing) {
        Signal();
        return;
      }  // Reject nested host-loop reentry.
      if (!executor->IsCurrent() ||
          (owner_set && owner != std::this_thread::get_id())) {
        closing = true;
        if (!startup_error) {
          startup_error = true;
          Emit(DM_EVENT_ERROR, 0, DM_CONFIGURATION_CONFLICT, 0,
               "Executor ran on a different thread");
        }
        // A live isolate must only shut down on its original owner thread.
        if (isolate) {
          Signal();
          return;
        }
        reject_thread = true;
      } else {
        performing = true;
        if (!owner_set) {
          owner = std::this_thread::get_id();
          owner_set = true;
        }
        if (phase == Phase::created) {
          phase = Phase::starting;
          start = !closing;
        }
      }
    }
    if (reject_thread) {
      Finish();
      return;
    }
    current_session = this;
    if (start) {
      Start();
    }
    // Control and message batches are bounded. Re-signal leftovers to yield
    // back to the host loop; never invoke a nested host/Dart_RunLoop.
    for (unsigned count = 0; count < 32; ++count) {
      Command command{};
      bool post = false, message = false;
      {
        std::lock_guard<std::mutex> guard(lock);
        if (closing) {
          break;
        }
        if (!commands.empty()) {
          command = std::move(commands.front());
          commands.pop_front();
          post = true;
        } else if (notifications) {
          --notifications;
          message = true;
        } else {
          break;
        }
      }
      if (post) {
        Post(command);
      }
      if (message) {
        Dart_EnterIsolate(isolate);
        Dart_EnterScope();
        if (!Error(Dart_HandleMessage(), true)) {
          Drain(true);
        }
        Dart_ExitScope();
        Dart_ExitIsolate();
      }
    }
    if (isolate) {
      Dart_EnterIsolate(isolate);
      bool live = Dart_HasLivePorts();
      int64_t exit_code = 0;
      if (!live && standalone) {
        Dart_EnterScope();
        exit_code = dm::dart_adapter::ExitCode();
        Dart_ExitScope();
      }
      Dart_ExitIsolate();
      std::lock_guard<std::mutex> guard(lock);
      if (!closing && !live && !notifications && commands.empty() &&
          !idle_reported) {
        idle_reported = true;
        OwnedValue status{};
        status.kind = DM_VALUE_INT64;
        status.integer = exit_code;
        Emit(DM_EVENT_IDLE, 0, DM_OK, status);
        if (behavior_flags & DM_SESSION_CLOSE_ON_IDLE) {
          closing = true;
        }
      }
    }
    bool finish;
    {
      std::lock_guard<std::mutex> guard(lock);
      finish = closing;
      performing = false;
      if (!finish && (!commands.empty() || notifications)) {
        Signal();
      }
    }
    if (finish) {
      Finish();
    }
    current_session = nullptr;
  }

  void StartupTimeout() {
    bool finish = false;
    {
      std::lock_guard<std::mutex> guard(lock);
      if (phase != Phase::created && phase != Phase::starting) {
        return;
      }
      if (startup_error) {
        return;
      }
      startup_error = true;
      closing = true;
      Emit(
          DM_EVENT_ERROR, 0, DM_TIMEOUT, 0,
          "Selected HostExecutor did not complete startup before the deadline");
      if (phase == Phase::created) {
        phase = Phase::closing;
        finish = true;
      } else {
        Signal();  // running startup cannot be interrupted; retain until
                   // returned
      }
    }
    if (finish) {
      Finish();
    }
  }
};

}  // namespace

struct DmSession {
  std::shared_ptr<Session> value;
};

extern "C" int32_t dm_session_open(const DmSessionOptions* options,
                                   DmEventCallback callback, void* context,
                                   DmSession** out) {
  if (out) {
    *out = nullptr;
  }
  if (!options || !out || !callback ||
      options->struct_size != sizeof(DmSessionOptions) ||
      options->abi_version != DM_ABI_VERSION || !options->program ||
      options->program->struct_size != sizeof(DmProgram) ||
      options->program->abi_version != DM_ABI_VERSION ||
      options->program->protocol_version != DM_PROTOCOL_VERSION ||
      (options->program->flags & ~(DM_PROGRAM_STANDALONE | DM_PROGRAM_MAIN)) ||
      !options->program->snapshot_data || !options->program->snapshot_text ||
      !options->program->program_id || !*options->program->program_id ||
      std::strlen(options->program->program_id) > 256 ||
      !options->program->runtime_build_id || !options->startup_timeout_ms ||
      options->startup_timeout_ms > 60000 || !options->max_pending_requests ||
      options->max_pending_requests > 256 || !options->executor ||
      !options->executor->value) {
    return DM_INVALID_ARGUMENT;
  }
  if (std::strcmp(options->program->runtime_build_id, dm_runtime_build_id())) {
    return DM_CONFIGURATION_CONFLICT;
  }
  auto s = std::make_shared<Session>();
  s->main_entry = options->program->flags & DM_PROGRAM_MAIN;
  if (options->behavior) {
    auto b = options->behavior;
    if (b->struct_size != sizeof(*b) || b->abi_version != DM_ABI_VERSION ||
        (b->flags & ~(DM_SESSION_ALLOW_EXIT | DM_SESSION_CLOSE_ON_ERROR |
                      DM_SESSION_CLOSE_ON_IDLE))) {
      return DM_INVALID_ARGUMENT;
    }
    s->behavior_flags = b->flags;
  }
  s->standalone = s->behavior_flags & DM_SESSION_ALLOW_EXIT;
  if (s->standalone && !(options->program->flags & DM_PROGRAM_STANDALONE)) {
    return DM_CONFIGURATION_CONFLICT;
  }
  if (options->context) {
    auto c = options->context;
    if (c->struct_size != sizeof(*c) || c->abi_version != DM_ABI_VERSION ||
        (c->startup_argument_count && !c->startup_arguments)) {
      return DM_INVALID_ARGUMENT;
    }
    if (c->script_uri) {
      s->script_uri = c->script_uri;
    }
    if (s->script_uri.find(':') == std::string::npos) {
      return DM_INVALID_ARGUMENT;
    }
    if (c->package_config_uri) {
      s->packages_uri = c->package_config_uri;
      if (s->packages_uri.find(':') == std::string::npos) {
        return DM_INVALID_ARGUMENT;
      }
    }
    if (c->startup_argument_count && !s->main_entry) {
      return DM_INVALID_ARGUMENT;
    }
    for (uint32_t i = 0; i < c->startup_argument_count; ++i) {
      if (!c->startup_arguments[i]) {
        return DM_INVALID_ARGUMENT;
      }
      s->startup_arguments.emplace_back(c->startup_arguments[i]);
    }
  }
  s->executor = options->executor->value;
  s->data = options->program->snapshot_data;
  s->text = options->program->snapshot_text;
  s->build = options->program->program_id;
  s->max_pending = options->max_pending_requests;
  s->callback = callback;
  s->context = context;
  {
    std::lock_guard<std::mutex> guard(manager_lock);
    if (!active_session.expired() || vm_phase == VMPhase::shutdown) {
      return DM_CONFIGURATION_CONFLICT;
    }
    if (process_data && (process_data != s->data || process_text != s->text ||
                         process_build != s->build)) {
      return DM_CONFIGURATION_CONFLICT;
    }
    active_session = s;
  }
  if (!s->executor->Bind([s] { s->Perform(); })) {
    std::lock_guard<std::mutex> guard(manager_lock);
    active_session.reset();
    return DM_CONFIGURATION_CONFLICT;
  }
  {
    std::lock_guard<std::mutex> guard(manager_lock);
    if (!process_data) {
      process_data = s->data;
      process_text = s->text;
      process_build = s->build;
    }
  }
  *out = new DmSession{s};

  // Hold the session lock while signalling; a target loop may already run.
  {
    std::lock_guard<std::mutex> guard(s->lock);
    s->Signal();
  }
  dm::Watchdogs().Post(
      [weak = std::weak_ptr<Session>(s)] {
        if (auto session = weak.lock()) {
          session->StartupTimeout();
        }
      },
      options->startup_timeout_ms);
  return DM_OK;
}

extern "C" int32_t dm_session_send(DmSession* handle, int64_t id,
                                   const char* route, const DmValue* arguments,
                                   uint32_t argument_count) {
  if (!handle || !route || !*route || std::strlen(route) > 64 || id <= 0) {
    return DM_INVALID_ARGUMENT;
  }
  if (argument_count > DM_MAX_ARGUMENTS || (argument_count && !arguments)) {
    return DM_INVALID_ARGUMENT;
  }
  std::vector<OwnedValue> copied(argument_count);
  uint64_t payload_size = 0;
  for (uint32_t i = 0; i < argument_count; ++i) {
    if (!OwnedValue::Copy(&arguments[i], &copied[i])) {
      return DM_INVALID_ARGUMENT;
    }
    payload_size += copied[i].bytes.size();
    if (payload_size > DM_MAX_PAYLOAD_BYTES) {
      return DM_INVALID_ARGUMENT;
    }
  }
  auto s = handle->value;
  std::lock_guard<std::mutex> guard(s->lock);
  if (s->closing || s->phase == Phase::closed) {
    return DM_CLOSED;
  }
  if (s->phase != Phase::ready) {
    return DM_NOT_READY;
  }
  if (s->main_entry) {
    return DM_NOT_SUPPORTED;
  }
  if (s->requests.count(id)) {
    return DM_INVALID_ARGUMENT;
  }
  if (s->requests.size() >= s->max_pending) {
    return DM_BACKPRESSURE;
  }
  s->requests.insert(id);
  s->commands.push_back({id, route, std::move(copied)});
  s->Signal();
  return DM_OK;
}

extern "C" int32_t dm_session_close(DmSession* handle) {
  if (!handle) {
    return DM_INVALID_ARGUMENT;
  }
  auto s = handle->value;
  bool finish = false;
  {
    std::lock_guard<std::mutex> guard(s->lock);
    if (s->phase == Phase::closed || s->phase == Phase::closing) {
      return DM_OK;
    }
    s->closing = true;
    if (s->phase == Phase::created) {
      s->phase = Phase::closing;
      finish = true;
    } else {
      s->Signal();
    }
  }
  if (finish) {
    s->Finish();  // No Dart work started; no loop required for cleanup.
  }
  return DM_OK;
}

extern "C" void dm_session_release(DmSession* handle) {
  delete handle;
}

extern "C" void dm_executor_release(DmExecutor* executor) {
  delete executor;
}

extern "C" const char* dm_runtime_build_id() {
  return DM_RUNTIME_BUILD_ID;
}

extern "C" const char* dm_runtime_version() {
  return Dart_VersionString();
}

extern "C" DmStatus dm_service_configure(uint16_t port) {
  std::lock_guard<std::mutex> guard(manager_lock);
  if (!active_session.expired() || vm_phase != VMPhase::not_started) {
    return DM_CONFIGURATION_CONFLICT;
  }
  return dm::dart_adapter::ConfigureService(port);
}

extern "C" DmStatus dm_service_uri(char* buffer, uint64_t capacity,
                                   uint64_t* required) {
  return dm::dart_adapter::ServiceUri(buffer, capacity, required);
}

extern "C" DmStatus dm_runtime_configure(const DmRuntimeOptions* options) {
  if (!options || options->struct_size != sizeof(*options) ||
      options->abi_version != DM_ABI_VERSION) {
    return DM_INVALID_ARGUMENT;
  }
  std::lock_guard<std::mutex> guard(manager_lock);
  if (!active_session.expired() || vm_phase != VMPhase::not_started) {
    return DM_CONFIGURATION_CONFLICT;
  }
  return dm::dart_adapter::ConfigureRuntime(*options);
}

// Final process shutdown for both standalone and embedding hosts. Session
// close never invokes it; cleanup is irreversible and cannot be followed by
// reopen.
extern "C" int dm_runtime_shutdown(void) {
  // Never join the callback worker from itself or while holding manager_lock:
  // the final CLOSED callback may still be returning into the runtime.
  if (dm::Callbacks().IsCurrent() || dm::Watchdogs().IsCurrent()) {
    return DM_CONFIGURATION_CONFLICT;
  }
  std::lock_guard<std::mutex> shutdown_guard(shutdown_lock);
  bool cleanup_vm;
  {
    std::lock_guard<std::mutex> guard(manager_lock);
    if (!active_session.expired()) {
      return DM_CONFIGURATION_CONFLICT;
    }
    if (vm_phase == VMPhase::shutdown) {
      return shutdown_status;
    }
    cleanup_vm = vm_phase == VMPhase::running;
    vm_phase =
        VMPhase::shutdown;  // Terminal, even before the first VM attempt.
  }
  std::string failure;
  if (cleanup_vm && !dm::dart_adapter::Cleanup(&failure)) {
    shutdown_status = DM_DART_ERROR;
  }
  dm::Watchdogs().Stop(false);
  dm::Callbacks().Stop(true);
  return shutdown_status;
}

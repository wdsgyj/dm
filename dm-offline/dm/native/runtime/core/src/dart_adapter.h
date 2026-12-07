#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "dm_runtime.h"
#include "include/dart_api.h"

namespace dm::dart_adapter {

// The only layer allowed to reference SDK-private C++/Dart bootstrap hooks.
// Compiled with the exact same upstream revision/config as the static VM.
bool Initialize(std::string* failure, const uint8_t* data, const uint8_t* text);

int32_t ConfigureService(uint16_t port);

int32_t ServiceUri(char* buffer, uint64_t capacity, uint64_t* required);

struct GroupState;

std::shared_ptr<GroupState> NewGroup(bool allow_exit, std::string script,
                                     std::string packages,
                                     std::function<void()> wake);

Dart_Isolate CreateRoot(const std::shared_ptr<GroupState>& group,
                        const uint8_t* data, const uint8_t* text,
                        Dart_IsolateFlags* flags, char** error);

void BeginClose(const std::shared_ptr<GroupState>& group);

bool ChildrenClosed(const std::shared_ptr<GroupState>& group);

Dart_Handle SetupCoreLibraries(bool allow_exit, const char* script,
                               const char* packages);

int32_t ConfigureRuntime(const DmRuntimeOptions& options);

bool Cleanup(std::string* failure);

Dart_Handle StartMain(Dart_Handle arguments);

int64_t ExitCode();

Dart_Handle DrainMicrotasks(Dart_Handle isolate_library,
                            Dart_Handle drain_name);

const char* DrainFunctionName();

}  // namespace dm::dart_adapter

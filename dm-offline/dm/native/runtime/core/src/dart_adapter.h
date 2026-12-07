#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "include/dart_api.h"
#include "internal/dm_session.h"

namespace dm::dart_adapter {

// Internal session policy adapter. Uses only dm_api.h and public Dart APIs.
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

Dart_Handle DrainMicrotasks();

}  // namespace dm::dart_adapter

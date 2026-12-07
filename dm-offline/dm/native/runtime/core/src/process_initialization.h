#pragma once

#include <string>

namespace dm::dart_adapter {

bool InitializeProcessSignals(std::string* failure);

bool InitializeICU(std::string* failure);

}  // namespace dm::dart_adapter

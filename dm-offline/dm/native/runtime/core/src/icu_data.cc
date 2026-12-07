#include <cstdint>

#include "process_initialization.h"
#include "unicode/udata.h"

// Compile from the locked DM ICU archive. Keep aligned, read-only data alive
// for the entire process; do not share the standalone driver's kIcuData symbol.
#ifndef DM_ICU_DATA_FILE
#error DM_ICU_DATA_FILE must name the locked third_party/icu/flutter/icudtl.dat
#endif
#if defined(__APPLE__)
asm(".section __TEXT,__const\n"
    ".globl _dm_runtime_icu_data\n.private_extern _dm_runtime_icu_data\n"
    ".p2align 4\n_dm_runtime_icu_data:\n"
    ".incbin \"" DM_ICU_DATA_FILE "\"\n");
#else
asm(".pushsection .rodata.dm_runtime_icu_data,\"a\",@progbits\n"
    ".globl dm_runtime_icu_data\n.hidden dm_runtime_icu_data\n"
    ".type dm_runtime_icu_data, %object\n.p2align 4\ndm_runtime_icu_data:\n"
    ".incbin \"" DM_ICU_DATA_FILE
    "\"\n"
    ".size dm_runtime_icu_data, .-dm_runtime_icu_data\n.popsection\n");
#endif
extern "C" const uint8_t dm_runtime_icu_data[];

namespace dm::dart_adapter {

bool InitializeICU(std::string* failure) {
  UErrorCode status = U_ZERO_ERROR;
  udata_setCommonData(dm_runtime_icu_data, &status);
  if (U_FAILURE(status)) {
    *failure =
        std::string("Initialize pinned ICU data: ") + u_errorName(status);
    return false;
  }
  return true;
}

}  // namespace dm::dart_adapter

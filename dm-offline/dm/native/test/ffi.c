#include <stdint.h>

__attribute__((visibility("default"))) int64_t dm_test_add(int64_t a,
                                                           int64_t b) {
  return a + b;
}

__attribute__((visibility("default"))) int64_t
dm_test_callback(int64_t (*callback)(int64_t), int64_t value) {
  return callback(value);
}

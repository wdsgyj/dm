#include "dm_runtime.h"

void header_probe(void) {
  DmValue values[] = {dm_value_null(),        dm_value_bool(1),
                      dm_value_int64(42),     dm_value_double(1.5),
                      dm_value_utf8("hi", 2), dm_value_bytes(0, 0)};
  (void)values;
}

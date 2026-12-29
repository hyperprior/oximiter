#include <stddef.h>
#include <stdint.h>
#include "../../ocr.h"

// bridge.blood: UTF-8 byte slices, without terminators. A result larger than
// outputLen reports the required capacity and leaves the buffer untouched.
int64_t oximiter_request(const uint8_t *db, size_t dbLen,
                         const uint8_t *jsonArgv, size_t argvLen,
                         uint8_t *output, size_t outputLen);

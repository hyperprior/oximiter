#pragma once
#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stddef.h>

// OCR receives only the final bitmap. Exclusions use top-left pixel coordinates.
bool ox_write_recognized_text(CGContextRef pdf, CGImageRef image, CGRect bounds,
                              const CGRect *exclusions, size_t count);

#pragma once
#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Both renderers use opaque four-byte pixels. Reject out-of-crop glyphs and
// empty areas (e.g. invisible text on a blank background). Pixel variation
// cannot authenticate a PDF's Unicode mapping or prove that a glyph is visible.
static bool glyph_has_ink(const uint8_t *pixels, size_t stride, int width, int height,
                          double left, double top, double right, double bottom) {
    if (!(left >= 0 && top >= 0 && right <= width && bottom <= height &&
          left < right && top < bottom)) return false;
    int x0 = (int)left, x1 = (int)ceil(right), y0 = (int)top, y1 = (int)ceil(bottom);
    uint32_t first = ((const uint32_t *)(pixels + y0 * stride))[x0];
    for (int y = y0; y < y1; y++) {
        const uint32_t *row = (const uint32_t *)(pixels + y * stride);
        for (int x = x0; x < x1; x++) if (row[x] != first) return true;
    }
    return false;
}

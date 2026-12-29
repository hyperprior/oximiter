#pragma once
#include <stdint.h>

// Matches RasterSpec in reader.blood. The viewport is in device pixels,
// measured from the top left of the rotated crop box. Pages are one-based.
typedef struct RasterSpec {
    uint32_t page, width, height;
    float scale, x, y;
} RasterSpec;

#ifdef __APPLE__
#include <IOSurface/IOSurface.h>
IOSurfaceRef ox_render_surface(uint64_t doc, const RasterSpec *spec) CF_RETURNS_RETAINED;
IOSurfaceRef ox_pdf_surface(uint64_t doc, const RasterSpec *spec) CF_RETURNS_RETAINED;
#endif

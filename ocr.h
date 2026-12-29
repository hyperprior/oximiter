#pragma once
#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __OBJC__
#import <PDFKit/PDFKit.h>
#else
typedef void PDFDocument;
#endif

// Trusted PDFs only. The bitmap and exclusions use the displayed crop.
bool ox_write_original_text(CGContextRef pdf, CGContextRef bitmap, CGRect bounds,
                            const CGRect *exclusions, size_t count, PDFDocument *source, uint32_t number);

// OCR receives only the final bitmap. Exclusions use top-left pixel coordinates.
bool ox_write_recognized_text(CGContextRef pdf, CGImageRef image, CGRect bounds,
                              const CGRect *exclusions, size_t count);

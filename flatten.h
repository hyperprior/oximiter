// Included by pdf.c to share the reader's document handles and crop transforms.
#include <errno.h>
#include <sys/stat.h>
#ifdef __APPLE__
#include "ocr.h"
typedef CGContextRef FlatContext;
#else
#include <cairo/cairo-pdf.h>
typedef cairo_t *FlatContext;
#endif

enum { REDACT, PEN, LINE, BOX, MARK_FLOATS = 6 };
enum { IMAGE_ONLY, OCR_TEXT, ORIGINAL_TEXT };

typedef struct {
    const float *marks;
    size_t length;
    uint32_t number;
    int width, height;
    int text_layer;
    bool text_failed;
} FlatPage;

typedef struct {
    int fd;
    bool failed;
} FlatOutput;

static bool write_pdf(FlatOutput *out, const uint8_t *bytes, size_t length) {
    if (out->failed) return false;
    while (length) {
        ssize_t n = write(out->fd, bytes, length);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            out->failed = true;
            return false;
        }
        bytes += n;
        length -= n;
    }
    return true;
}

static bool valid_mark(const float *m, uint32_t pages) {
    if (!(m[0] >= 1 && (double)m[0] <= pages) || m[0] != (uint32_t)m[0] ||
        !(m[1] >= REDACT && m[1] <= BOX) || m[1] != (int)m[1]) return false;
    for (int i = 2; i < MARK_FLOATS; i++)
        if (!(m[i] >= 0 && m[i] <= 1)) return false;
    bool dx = m[2] != m[4], dy = m[3] != m[5];
    if (m[1] == PEN) return true;
    return m[1] == LINE ? dx || dy : dx && dy;
}

static int pixel_ceiling(double x) {
    int i = (int)x;
    return i + (x > i);
}

static bool raster_size(FlatPage *p, double width, double height) {
    if (!(width > 0 && height > 0 && isfinite(width) && isfinite(height))) return false;
    // At most 64 MiB of opaque pixels for the current page, even for posters.
    double longest = width > height ? width : height;
    double scale = longest * 2.5 > 4096 ? 4096 / longest : 2.5;
    p->width = pixel_ceiling(width * scale);
    p->height = pixel_ceiling(height * scale);
    return p->width && p->height;
}

static void draw_marks(FlatContext ctx, const FlatPage *p) {
    double stroke = p->width * 0.004;
#ifdef __APPLE__
    CGContextSetRGBStrokeColor(ctx, 1, 0, 0, 1);
    CGContextSetRGBFillColor(ctx, 1, 0, 0, 1);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineWidth(ctx, stroke);
#else
    cairo_set_source_rgb(ctx, 1, 0, 0);
    cairo_set_line_cap(ctx, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_width(ctx, stroke);
#endif
    for (size_t i = 0; i < p->length; i += MARK_FLOATS) {
        const float *m = p->marks + i;
        if ((uint32_t)m[0] != p->number || m[1] == REDACT) continue;
        double x = m[2] * (double)p->width, y = m[3] * (double)p->height;
        double u = m[4] * (double)p->width, v = m[5] * (double)p->height;
#ifdef __APPLE__
        if (m[1] == BOX) {
            CGContextStrokeRect(ctx, CGRectStandardize(CGRectMake(x, y, u - x, v - y)));
        } else if (x == u && y == v) {
            CGContextFillEllipseInRect(ctx, CGRectMake(x - stroke / 2, y - stroke / 2, stroke, stroke));
        } else {
            CGContextMoveToPoint(ctx, x, y);
            CGContextAddLineToPoint(ctx, u, v);
            CGContextStrokePath(ctx);
        }
#else
        if (m[1] == BOX) cairo_rectangle(ctx, x, y, u - x, v - y);
        else {
            cairo_move_to(ctx, x, y);
            cairo_line_to(ctx, u, v);
        }
        cairo_stroke(ctx);
#endif
    }
}

typedef struct { int left, top, right, bottom; } PixelBox;

static bool redaction_box(const FlatPage *p, size_t i, PixelBox *box) {
    const float *m = p->marks + i;
    if ((uint32_t)m[0] != p->number || m[1] != REDACT) return false;
    double x = m[2] * (double)p->width, y = m[3] * (double)p->height;
    double u = m[4] * (double)p->width, v = m[5] * (double)p->height;
    *box = (PixelBox){ (int)(x < u ? x : u), (int)(y < v ? y : v),
                       pixel_ceiling(x > u ? x : u), pixel_ceiling(y > v ? y : v) };
    return true;
}

// Both bitmaps are opaque, four bytes per pixel, row zero at the visible top.
// Overwrite every touched pixel before either the OCR or PDF encoder runs.
static void redact_pixels(const FlatPage *p, uint8_t *pixels, size_t stride) {
    for (size_t i = 0; i < p->length; i += MARK_FLOATS) {
        PixelBox b;
        if (!redaction_box(p, i, &b)) continue;
        for (int row = b.top; row < b.bottom; row++)
            memset(pixels + row * stride + b.left * 4, 0, (b.right - b.left) * 4);
    }
}

#ifdef __APPLE__
static bool write_page_text(CGContextRef pdf, CGImageRef image, CGRect bounds, const FlatPage *p,
                            uint64_t doc, CGContextRef bitmap) {
    size_t count = 0;
    for (size_t i = 0; i < p->length; i += MARK_FLOATS)
        if (p->marks[i] == p->number && p->marks[i + 1] == REDACT) count++;
    CGRect *masks = count ? calloc(count, sizeof(*masks)) : NULL;
    if (count && !masks) return false;
    size_t n = 0;
    for (size_t i = 0; i < p->length; i += MARK_FLOATS) {
        PixelBox b;
        if (redaction_box(p, i, &b))
            masks[n++] = CGRectMake(b.left, b.top, b.right - b.left, b.bottom - b.top);
    }
    bool ok = p->text_layer == ORIGINAL_TEXT
        ? ox_write_original_text(pdf, bitmap, bounds, masks, n, (void *)(uintptr_t)doc, p->number)
        : ox_write_recognized_text(pdf, image, bounds, masks, n);
    free(masks);
    return ok;
}

static size_t consume_pdf(void *info, const void *bytes, size_t length) {
    return write_pdf(info, bytes, length) ? length : 0;
}

static bool flatten_page(uint64_t doc, FlatContext pdf, FlatPage *p) {
    CGPDFPageRef page = CGPDFDocumentGetPage(ox_document_ref(doc), p->number);
    if (!page) return false;
    CGSize size = rotated_size(page);
    if (!raster_size(p, size.width, size.height)) return false;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!space) return false;
    CGContextRef ctx = CGBitmapContextCreate(NULL, p->width, p->height, 8, p->width * 4, space,
                                            kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    if (!ctx) return false;
    CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, p->width, p->height));
    CGContextTranslateCTM(ctx, 0, p->height);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextSaveGState(ctx);
    CGContextScaleCTM(ctx, p->width, p->height);
    CGContextConcatCTM(ctx, ox_display_transform(page));
    CGContextDrawPDFPage(ctx, page);
    CGContextRestoreGState(ctx);
    draw_marks(ctx, p);
    CGContextFlush(ctx);
    redact_pixels(p, CGBitmapContextGetData(ctx), CGBitmapContextGetBytesPerRow(ctx));
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    if (!image) { CGContextRelease(ctx); return false; }
    CGRect bounds = CGRectMake(0, 0, size.width, size.height);
    CGContextBeginPage(pdf, &bounds);
    CGContextDrawImage(pdf, bounds, image);
    if (p->text_layer != IMAGE_ONLY && !write_page_text(pdf, image, bounds, p, doc, ctx)) p->text_failed = true;
    CGContextEndPage(pdf);
    CGImageRelease(image);
    CGContextRelease(ctx);
    return !p->text_failed;
}
#else
#include "ocr_linux.h"
static cairo_status_t consume_pdf(void *info, const unsigned char *bytes, unsigned length) {
    return write_pdf(info, bytes, length) ? CAIRO_STATUS_SUCCESS : CAIRO_STATUS_WRITE_ERROR;
}

static bool flatten_page(uint64_t doc, FlatContext pdf, FlatPage *p) {
    PopplerDocument *source = ((Document *)(uintptr_t)doc)->pdf;
    PopplerPage *page = poppler_document_get_page(source, p->number - 1);
    if (!page) return false;
    double width, height;
    poppler_page_get_size(page, &width, &height);
    if (!raster_size(p, width, height)) {
        g_object_unref(page);
        return false;
    }
    cairo_surface_t *image = cairo_image_surface_create(CAIRO_FORMAT_RGB24, p->width, p->height);
    cairo_t *ctx = cairo_create(image);
    cairo_set_source_rgb(ctx, 1, 1, 1);
    cairo_paint(ctx);
    cairo_save(ctx);
    cairo_scale(ctx, p->width / width, p->height / height);
#if !POPPLER_CHECK_VERSION(25, 2, 0)
    // Legacy Poppler's document-only mode still prints form widgets.
    GList *fields = poppler_page_get_form_field_mapping(page);
    if (fields) {
        poppler_page_free_form_field_mapping(fields);
        cairo_destroy(ctx);
        cairo_surface_destroy(image);
        g_object_unref(page);
        return false;
    }
#endif
    render_base(page, ctx);
    cairo_restore(ctx);
    draw_marks(ctx, p);
    bool ok = cairo_status(ctx) == CAIRO_STATUS_SUCCESS;
    cairo_destroy(ctx);
    cairo_surface_flush(image);
    if (ok && cairo_surface_status(image) == CAIRO_STATUS_SUCCESS) {
        redact_pixels(p, cairo_image_surface_get_data(image), cairo_image_surface_get_stride(image));
        cairo_surface_mark_dirty(image);
        cairo_pdf_surface_set_size(cairo_get_target(pdf), width, height);
        cairo_save(pdf);
        cairo_scale(pdf, width / p->width, height / p->height);
        if (p->text_layer == ORIGINAL_TEXT)
            p->text_failed = !write_original_text(pdf, image, p, page, width, height);
        else if (p->text_layer == OCR_TEXT)
            p->text_failed = !write_page_text(pdf, image, p);
        cairo_set_source_surface(pdf, image, 0, 0);
        cairo_pattern_set_filter(cairo_get_source(pdf), CAIRO_FILTER_NEAREST);
        cairo_paint(pdf);
        cairo_restore(pdf);
        cairo_show_page(pdf);
        ok = !p->text_failed && cairo_status(pdf) == CAIRO_STATUS_SUCCESS;
    } else ok = false;
    g_object_unref(page);
    cairo_surface_destroy(image);
    return ok;
}
#endif

int32_t ox_pdf_flatten(uint64_t doc, int32_t output, const float *segments, size_t length, int32_t text_layer) {
    struct stat st;
    if (text_layer < IMAGE_ONLY || text_layer > ORIGINAL_TEXT) return 0;
    if (!doc || !segments || !length || length % MARK_FLOATS || length > SIZE_MAX / sizeof(float) ||
        fstat(output, &st) || !S_ISREG(st.st_mode) || st.st_size || lseek(output, 0, SEEK_SET) < 0) return 0;
    uint64_t pages = ox_pdf_count(doc);
    if (!pages || pages > INT32_MAX) return 0;
    for (size_t i = 0; i < length; i += MARK_FLOATS)
        if (!valid_mark(segments + i, pages)) return 0;

    FlatOutput out = { .fd = output };
#ifdef __APPLE__
    CGDataConsumerCallbacks callbacks = { consume_pdf, NULL };
    CGDataConsumerRef consumer = CGDataConsumerCreate(&out, &callbacks);
    if (!consumer) return 0;
    CGContextRef pdf = CGPDFContextCreate(consumer, NULL, NULL);
    CGDataConsumerRelease(consumer);
    if (!pdf) return 0;
#else
    cairo_surface_t *surface = cairo_pdf_surface_create_for_stream(consume_pdf, &out, 1, 1);
    cairo_t *pdf = cairo_create(surface);
#endif
    FlatPage page = { .marks = segments, .length = length, .text_layer = text_layer };
    bool ok = true;
    for (page.number = 1; page.number <= pages && ok && !out.failed; page.number++)
        ok = flatten_page(doc, pdf, &page);
#ifdef __APPLE__
    CGPDFContextClose(pdf);
    CGContextRelease(pdf);
#else
    cairo_destroy(pdf);
    cairo_surface_finish(surface);
    ok = ok && cairo_surface_status(surface) == CAIRO_STATUS_SUCCESS;
    cairo_surface_destroy(surface);
#endif
    if (page.text_failed) return -text_layer;
    return ok && !out.failed && lseek(output, 0, SEEK_CUR) > 0 && fsync(output) == 0 &&
           lseek(output, 0, SEEK_SET) == 0;
}

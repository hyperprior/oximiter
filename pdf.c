#include "index.h"
#include <stdint.h>
#include <stddef.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "raster.h"

// A selection is a snapshot; neither query nor free needs the page or document.
typedef struct {
    uint8_t *text;
    uint32_t bytes, count;
    float rects[];
} Selection;

uint64_t ox_pdf_selection_data(uint64_t handle, uint8_t *text, size_t textCap,
                               float *rects, size_t floatCap) {
    Selection *s = (Selection *)(uintptr_t)handle;
    if (!s) return 0;
    if (text && textCap >= s->bytes) memcpy(text, s->text, s->bytes);
    size_t floats = (size_t)s->count * 4;
    if (rects && floatCap >= floats) memcpy(rects, s->rects, floats * sizeof(float));
    return ((uint64_t)s->count << 32) | s->bytes;
}

static void add_line(Selection *s, double x0, double y0, double x1, double y1) {
    float left = x0 < 0 ? 0 : x0, top = y0 < 0 ? 0 : y0;
    float right = x1 > 1 ? 1 : x1, bottom = y1 > 1 ? 1 : y1;
    if (!(left < right && top < bottom)) return;
    float *r = s->rects + (size_t)s->count++ * 4;
    r[0] = left;
    r[1] = top;
    r[2] = right - left;
    r[3] = bottom - top;
}

#ifdef __APPLE__
#include <CoreGraphics/CoreGraphics.h>
#include <IOSurface/IOSurface.h>

// selection.m owns the PDFDocument backing both PDFKit and the rasterizer.
extern CGPDFDocumentRef ox_document_ref(uint64_t doc);

uint64_t ox_pdf_count(uint64_t doc) { return CGPDFDocumentGetNumberOfPages(ox_document_ref(doc)); }

static CGSize rotated_size(CGPDFPageRef page) {
    CGRect box = CGRectIntersection(CGPDFPageGetBoxRect(page, kCGPDFCropBox),
                                     CGPDFPageGetBoxRect(page, kCGPDFMediaBox));
    return CGPDFPageGetRotationAngle(page) % 180 == 0 ? box.size : CGSizeMake(box.size.height, box.size.width);
}

void ox_pdf_size(uint64_t doc, uint32_t number, float *size) {
    CGPDFPageRef page = CGPDFDocumentGetPage(ox_document_ref(doc), number);
    if (!page) return;
    CGSize bounds = rotated_size(page);
    size[0] = bounds.width;
    size[1] = bounds.height;
}

static int draw_pdf(uint64_t doc, const RasterSpec *r, IOSurfaceRef surface) {
    CGPDFPageRef page = CGPDFDocumentGetPage(ox_document_ref(doc), r->page);
    if (!page) return 0;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(IOSurfaceGetBaseAddress(surface), r->width, r->height, 8,
                                             IOSurfaceGetBytesPerRow(surface), space,
                                             kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    if (!ctx) return 0;
    CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, r->width, r->height));
    CGSize size = rotated_size(page);
    // The page transform handles rotation and cropping but can leave a page
    // at its original size in a larger destination. Scale the context itself.
    CGContextTranslateCTM(ctx, -r->x, r->height + r->y);
    CGContextScaleCTM(ctx, r->scale, r->scale);
    CGRect rect = CGRectMake(0, -size.height, size.width, size.height);
    CGContextConcatCTM(ctx, CGPDFPageGetDrawingTransform(page, kCGPDFCropBox, rect, 0, true));
    CGContextDrawPDFPage(ctx, page);
    CGContextRelease(ctx);
    return 1;
}

extern IOSurfaceRef ox_create_surface(uint32_t width, uint32_t height);

IOSurfaceRef ox_render_surface(uint64_t doc, const RasterSpec *r) {
    IOSurfaceRef surface = ox_create_surface(r->width, r->height);
    if (!surface) return NULL;
    if (IOSurfaceLock(surface, 0, NULL) == 0) {
        int ok = draw_pdf(doc, r, surface);
        if (IOSurfaceUnlock(surface, 0, NULL) == 0 && ok) return surface;
    }
    CFRelease(surface);
    return NULL;
}

// PDFKit reports selection bounds in unrotated PDF user space. Use the
// rasterizer's transform in both directions, flipping to a top-left origin.
CGAffineTransform ox_display_transform(CGPDFPageRef page) {
    CGSize size = rotated_size(page);
    CGRect bounds = CGRectMake(0, 0, size.width, size.height);
    CGAffineTransform draw = CGPDFPageGetDrawingTransform(page, kCGPDFCropBox, bounds, 0, true);
    CGAffineTransform normalize = CGAffineTransformMake(1 / size.width, 0, 0, -1 / size.height, 0, 1);
    return CGAffineTransformConcat(draw, normalize);
}

// PDFKit can encode directly into the tail of the selection allocation.
void *ox_selection_alloc(size_t bytes, size_t lines, uint8_t **text) {
    if (!bytes || bytes > UINT32_MAX || !lines || lines > UINT32_MAX) return NULL;
    Selection *s = malloc(sizeof(*s) + lines * 4 * sizeof(float) + bytes);
    if (!s) return NULL;
    s->bytes = bytes;
    s->count = 0;
    *text = s->text = (uint8_t *)(s->rects + lines * 4);
    return s;
}

uint32_t ox_selection_line(void *selection, CGRect r) {
    add_line(selection, CGRectGetMinX(r), CGRectGetMinY(r), CGRectGetMaxX(r), CGRectGetMaxY(r));
    return ((Selection *)selection)->count;
}

void ox_pdf_selection_free(uint64_t handle) { free((void *)(uintptr_t)handle); }
#else
#include <poppler/glib/poppler.h>
#include <cairo/cairo.h>
#include <errno.h>
#include <sys/stat.h>
#include <sys/wait.h>

typedef struct {
    PopplerRectangle box;
    int vertical, reverse;
} TextLine;

// PopplerPage caches its parsed text. Keep just the active text page while
// dragging; a selection snapshot never holds a reference to this cache.
typedef struct {
    PopplerDocument *pdf;
    PopplerPage *page;
    TextLine *lines;
    int count;
    double width, height;
} Document;

static void clear_layout(Document *doc) {
    g_clear_object(&doc->page);
    g_clear_pointer(&doc->lines, g_free);
    doc->count = 0;
}

uint64_t ox_pdf_open(int32_t fd, uint64_t length) {
    // Poppler takes ownership of its descriptor even on failure.
    (void)length;
    int copy = dup(fd);
    if (copy < 0) return 0;
    PopplerDocument *pdf = poppler_document_new_from_fd(copy, NULL, NULL);
    if (!pdf) return 0;
    Document *doc = g_new0(Document, 1);
    doc->pdf = pdf;
    return (uintptr_t)doc;
}

void ox_pdf_close(uint64_t handle) {
    Document *doc = (Document *)(uintptr_t)handle;
    clear_layout(doc);
    g_object_unref(doc->pdf);
    g_free(doc);
}

uint64_t ox_pdf_count(uint64_t doc) {
    return poppler_document_get_n_pages(((Document *)(uintptr_t)doc)->pdf);
}

void ox_pdf_size(uint64_t doc, uint32_t number, float *size) {
    PopplerPage *page = poppler_document_get_page(((Document *)(uintptr_t)doc)->pdf, number - 1);
    if (!page) return;
    double w, h;
    poppler_page_get_size(page, &w, &h);
    g_object_unref(page);
    size[0] = w;
    size[1] = h;
}

// Link mappings are already rotated, but PopplerDest is relative to the
// unrotated crop. GLib has no rotation getter. Compare an annotation's raw
// and displayed centers to recover the quarter-turns when possible.
static int page_turns(PopplerPage *page, double width, double height) {
    double w, h;
    poppler_page_get_size(page, &w, &h);
    int turns = w == width ? 0 : -1;
    GList *annotations = poppler_page_get_annot_mapping(page);
    for (GList *it = annotations; it; it = it->next) {
        PopplerAnnotMapping *m = it->data;
        PopplerRectangle r;
        poppler_annot_get_rectangle(m->annot, &r);
        double x = r.x1 + r.x2 - width, y = r.y1 + r.y2 - height;
        if (fabs(x) + fabs(y) < 0.001) continue;
        double dx = m->area.x1 + m->area.x2 - w, dy = m->area.y1 + m->area.y2 - h;
        for (int i = 0; i < 4; i++) {
            if (fabs(x - dx) + fabs(y - dy) < 0.001) {
                turns = i;
                break;
            }
            double old = x;
            x = y;
            y = -old;
        }
        break;
    }
    poppler_page_free_annot_mapping(annotations);
    return turns;
}

static void link_point(PopplerPage *page, const PopplerDest *dest, float *point) {
    bool left = dest->change_left || dest->type == POPPLER_DEST_FITR;
    bool top = dest->change_top || dest->type == POPPLER_DEST_FITR;
    if (!left && !top) return;
    PopplerRectangle crop;
    poppler_page_get_crop_box(page, &crop);
    double w = crop.x2 - crop.x1, h = crop.y2 - crop.y1;
    if (w <= 0 || h <= 0) return;
    double x = CLAMP(dest->left / w, 0, 1), y = CLAMP(1 - dest->top / h, 0, 1);
    // Leave missing axes (or an ambiguous sideways page) at the origin.
    switch (page_turns(page, w, h)) {
        case 0: point[0] = left ? x : 0;     point[1] = top ? y : 0;      break;
        case 1: point[0] = top ? 1 - y : 0;  point[1] = left ? x : 0;     break;
        case 2: point[0] = left ? 1 - x : 0; point[1] = top ? 1 - y : 0;  break;
        case 3: point[0] = top ? y : 0;      point[1] = left ? 1 - x : 0; break;
    }
}

static int64_t link_page(PopplerDocument *pdf, PopplerDest *dest, float *point) {
    if (!dest) return -1;
    PopplerDest *named = NULL;
    if (dest->type == POPPLER_DEST_NAMED) {
        if (!dest->named_dest) return -1;
        named = poppler_document_find_dest(pdf, dest->named_dest);
        if (!named) return -1;
        dest = named;
    }
    int number = dest->page_num;
    if (dest->type == POPPLER_DEST_UNKNOWN || number < 1 || number > poppler_document_get_n_pages(pdf))
        number = -1;
    else {
        PopplerPage *page = poppler_document_get_page(pdf, number - 1);
        if (page) {
            link_point(page, dest, point);
            g_object_unref(page);
        } else number = -1;
    }
    if (named) poppler_dest_free(named);
    return number;
}

enum { WEB_CAPACITY = 4096 };

static bool web_url(const char *url, size_t length) {
    if (!g_utf8_validate(url, length, NULL)) return false;
    for (size_t i = 0; i < length; i++)
        if (g_ascii_iscntrl(url[i]) || url[i] == ' ') return false;
    GUri *uri = g_uri_parse(url, G_URI_FLAGS_ENCODED, NULL);
    if (!uri) return false;
    const char *scheme = g_uri_get_scheme(uri), *host = g_uri_get_host(uri);
    bool ok = host && *host && (!strcmp(scheme, "http") || !strcmp(scheme, "https"));
    g_uri_unref(uri);
    return ok;
}

int64_t ox_pdf_link(uint64_t handle, uint32_t number, float x, float y, float *point,
                    uint8_t *url, size_t capacity) {
    point[0] = point[1] = 0;
    if (capacity) url[0] = 0;
    if (!handle || !number || number > ox_pdf_count(handle) ||
        !(x >= 0 && x <= 1 && y >= 0 && y <= 1)) return 0;
    PopplerDocument *pdf = ((Document *)(uintptr_t)handle)->pdf;
    PopplerPage *page = poppler_document_get_page(pdf, number - 1);
    if (!page) return 0;
    double w, h;
    poppler_page_get_size(page, &w, &h);
    GList *links = poppler_page_get_link_mapping(page);
    g_object_unref(page);
    double px = x * w, py = (1.0 - y) * h, smallest = G_MAXDOUBLE;
    PopplerLinkMapping *hit = NULL;
    for (GList *it = links; it; it = it->next) {
        PopplerLinkMapping *m = it->data;
        PopplerRectangle r = m->area;
        if (px < r.x1 || px > r.x2 || py < r.y1 || py > r.y2) continue;
        double area = (r.x2 - r.x1) * (r.y2 - r.y1);
        if (area > 0 && area < smallest) {
            smallest = area;
            hit = m;
        }
    }
    int64_t result = hit ? -1 : 0;
    PopplerAction *action = hit ? hit->action : NULL;
    if (action && action->type == POPPLER_ACTION_GOTO_DEST) {
        result = link_page(pdf, action->goto_dest.dest, point);
        if (result > 0) {
            point[2] = hit->area.x1 / w;
            point[3] = 1 - hit->area.y2 / h;
            point[4] = (hit->area.x2 - hit->area.x1) / w;
            point[5] = (hit->area.y2 - hit->area.y1) / h;
        }
    } else if (capacity && action && action->type == POPPLER_ACTION_URI && action->uri.uri) {
        const char *uri = action->uri.uri;
        size_t limit = MIN(capacity, WEB_CAPACITY), length = strnlen(uri, limit);
        if (length < limit && web_url(uri, length)) {
            memcpy(url, uri, length + 1);
            result = -2;
        }
    }
    poppler_page_free_link_mapping(links);
    return result;
}

int32_t ox_pdf_web(const uint8_t *url, size_t length) {
    char address[WEB_CAPACITY];
    if (!length || length >= sizeof(address)) return 0;
    memcpy(address, url, length);
    address[length] = 0;
    if (!web_url(address, length)) return 0;
    char *args[] = {"xdg-open", address, NULL};
    return g_spawn_async(NULL, args, NULL, G_SPAWN_SEARCH_PATH | G_SPAWN_STDOUT_TO_DEV_NULL |
                         G_SPAWN_STDERR_TO_DEV_NULL, NULL, NULL, NULL, NULL);
}

int32_t ox_pdf_delete(uint64_t handle, int32_t source_fd, int32_t output_fd,
                      uint32_t first, uint32_t last) {
    if (!handle || !first || last < first) return 0;
    uint32_t count = ox_pdf_count(handle);
    if (last > count || (first == 1 && last == count)) return 0;
    PopplerDocument *pdf = ((Document *)(uintptr_t)handle)->pdf;
    if (!(poppler_document_get_permissions(pdf) & POPPLER_PERMISSIONS_OK_TO_ASSEMBLE)) return 0;
    struct stat st;
    off_t offset = lseek(source_fd, 0, SEEK_CUR);
    if (offset < 0 || fstat(output_fd, &st) || !S_ISREG(st.st_mode) || st.st_size ||
        lseek(output_fd, 0, SEEK_SET) < 0) return 0;

    char keep[32];
    if (first == 1) g_snprintf(keep, sizeof(keep), "%u-z", last + 1);
    else if (last == count) g_snprintf(keep, sizeof(keep), "1-%u", first - 1);
    else g_snprintf(keep, sizeof(keep), "1-%u,%u-z", first - 1, last + 1);
    // Use the original as primary input to retain outlines and named links.
    // Reopening stdin gives qpdf its own seekable input on Linux. Its stdout
    // goes straight to the exclusive output descriptor, never to the app.
    char *args[] = {"qpdf", "/dev/fd/0", "--stream-data=preserve", "--pages", ".", keep, "--", "-", NULL};
    GPid pid;
    GError *error = NULL;
    if (!g_spawn_async_with_fds(NULL, args, NULL, G_SPAWN_SEARCH_PATH | G_SPAWN_DO_NOT_REAP_CHILD |
                                G_SPAWN_STDERR_TO_DEV_NULL, NULL, NULL, &pid,
                                source_fd, output_fd, -1, &error)) {
        int missing = g_error_matches(error, G_SPAWN_ERROR, G_SPAWN_ERROR_NOENT);
        g_error_free(error);
        return missing ? -1 : 0;
    }
    int status;
    pid_t child;
    do child = waitpid(pid, &status, 0); while (child < 0 && errno == EINTR);
    g_spawn_close_pid(pid);
    // Some /dev/fd implementations duplicate the shared file position.
    if (lseek(source_fd, 0, SEEK_CUR) != offset && lseek(source_fd, offset, SEEK_SET) < 0) return 0;
    if (child < 0 || !WIFEXITED(status)) return 0;
    int code = WEXITSTATUS(status);
    // qpdf returns 3 for a completed save with warnings.
    return (code == 0 || code == 3) && lseek(output_fd, 0, SEEK_SET) == 0;
}

uint64_t ox_pdf_find(uint64_t handle, uint32_t number, const uint8_t *query, size_t length,
                     float *rects, size_t capacity) {
    if (!number || length <= 1 || query[length - 1]) return 0;
    PopplerPage *page = poppler_document_get_page(((Document *)(uintptr_t)handle)->pdf, number - 1);
    if (!page) return 0;
    GList *hits = poppler_page_find_text(page, (const char *)query);
    double w, h;
    if (capacity) poppler_page_get_size(page, &w, &h);
    size_t count = 0;
    for (GList *it = hits; it; it = it->next, count++) {
        if (count >= capacity / 4) continue;
        // Unlike the glyph-layout API, Poppler's find results are bottom-up.
        PopplerRectangle *r = it->data;
        float *box = rects + count * 4;
        box[0] = r->x1 / w;
        box[1] = 1 - r->y2 / h;
        box[2] = (r->x2 - r->x1) / w;
        box[3] = (r->y2 - r->y1) / h;
    }
    g_list_free_full(hits, (GDestroyNotify)poppler_rectangle_free);
    g_object_unref(page);
    return count;
}

void ox_extract_batch(int fd, uint64_t length, uint32_t first, unsigned count,
                      PageText *text, const atomic_bool *cancelled) {
    uint64_t handle = ox_pdf_open(fd, length);
    if (!handle) return;
    Document *doc = (Document *)(uintptr_t)handle;
    for (unsigned i = 0; i < count && !atomic_load(cancelled); i++) {
        PopplerPage *page = poppler_document_get_page(doc->pdf, first - 1 + i);
        if (!page) break;
        char *s = poppler_page_get_text(page);
        g_object_unref(page);
        text[i].length = s ? strlen(s) : 0;
        text[i].bytes = strdup(s ? s : "");
        g_free(s);
    }
    ox_pdf_close(handle);
}

uint64_t ox_unicode_hits(uint64_t doc, uint32_t page, const char *bytes, size_t size,
                         const char *query, size_t length) {
    // Preserve Poppler's Unicode normalization and layout rules.
    (void)bytes;
    (void)size;
    return ox_pdf_find(doc, page, (const uint8_t *)query, length, NULL, 0);
}

// Match the exported page during review. An existing PDF annotation can
// itself be a removable black box covering text in the underlying page.
static void render_base(PopplerPage *page, cairo_t *ctx) {
#if POPPLER_CHECK_VERSION(25, 2, 0)
    poppler_page_render_full(page, ctx, false, POPPLER_RENDER_ANNOTS_NONE);
#else
    poppler_page_render_for_printing_with_options(page, ctx, POPPLER_PRINT_DOCUMENT);
#endif
}

static int32_t render_tile(uint64_t doc, const RasterSpec *r, uint8_t *rgba, size_t len, bool base) {
    if (len != (size_t)r->width * r->height * 4) return 0;
    PopplerPage *page = poppler_document_get_page(((Document *)(uintptr_t)doc)->pdf, r->page - 1);
    if (!page) return 0;
    cairo_surface_t *surface = cairo_image_surface_create_for_data(rgba, CAIRO_FORMAT_ARGB32,
                                                                   r->width, r->height, r->width * 4);
    cairo_t *ctx = cairo_create(surface);
    cairo_set_source_rgb(ctx, 1, 1, 1);
    cairo_paint(ctx);
    cairo_translate(ctx, -r->x, -r->y);
    cairo_scale(ctx, r->scale, r->scale);
    if (base) render_base(page, ctx);
    else poppler_page_render(page, ctx);
    cairo_surface_flush(surface);
    int ok = cairo_status(ctx) == CAIRO_STATUS_SUCCESS && cairo_surface_status(surface) == CAIRO_STATUS_SUCCESS;
    cairo_destroy(ctx);
    cairo_surface_destroy(surface);
    g_object_unref(page);
    // Cairo ARGB32 uses native byte order (BGRA on x86-64 and arm64).
    for (size_t i = 0; i < len; i += 4) {
        uint8_t b = rgba[i]; rgba[i] = rgba[i + 2]; rgba[i + 2] = b;
    }
    return ok;
}

int32_t ox_pdf_render(uint64_t doc, const RasterSpec *r, uint8_t *rgba, size_t len) {
    return render_tile(doc, r, rgba, len, false);
}

int32_t ox_pdf_render_base(uint64_t doc, const RasterSpec *r, uint8_t *rgba, size_t len) {
    return render_tile(doc, r, rgba, len, true);
}

void ox_pdf_selection_free(uint64_t handle) {
    Selection *s = (Selection *)(uintptr_t)handle;
    if (!s) return;
    g_free(s->text);
    g_free(s);
}

static void include_glyph(PopplerRectangle *box, PopplerRectangle r) {
    box->x1 = MIN(box->x1, r.x1);
    box->y1 = MIN(box->y1, r.y1);
    box->x2 = MAX(box->x2, r.x2);
    box->y2 = MAX(box->y2, r.y2);
}

static void load_layout(Document *doc, int index) {
    if (doc->page && poppler_page_get_index(doc->page) == index) return;
    clear_layout(doc);
    doc->page = poppler_document_get_page(doc->pdf, index);
    if (!doc->page) return;
    poppler_page_get_size(doc->page, &doc->width, &doc->height);
    guint n;
    PopplerRectangle *glyphs;
    if (!poppler_page_get_text_layout(doc->page, &glyphs, &n)) return;

    // Poppler's layout is in displayed crop points. Its zero-size entries
    // separate lines; synthesized inter-word spaces can have inverted edges.
    size_t capacity = 1;
    for (guint i = 0; i < n; i++) {
        PopplerRectangle r = glyphs[i];
        if (r.x1 == r.x2 && r.y1 == r.y2) capacity++;
    }
    doc->lines = g_new(TextLine, capacity);
    // Infer baseline direction from the first and last glyph centers.
    // A single glyph inherits the previous line's direction.
    int vertical = 0, reverse = 0;
    for (guint i = 0; i < n;) {
        PopplerRectangle a = glyphs[i++], b = a;
        if (a.x1 >= a.x2 || a.y1 >= a.y2) continue;
        TextLine *l = &doc->lines[doc->count++];
        l->box = a;
        while (i < n) {
            PopplerRectangle r = glyphs[i++];
            if (r.x1 == r.x2 && r.y1 == r.y2) break;
            if (r.x1 >= r.x2 || r.y1 >= r.y2) continue;
            include_glyph(&l->box, r);
            b = r;
        }
        double dx = b.x1 + b.x2 - a.x1 - a.x2, dy = b.y1 + b.y2 - a.y1 - a.y2;
        if (dx || dy) {
            vertical = fabs(dy) > fabs(dx);
            reverse = (vertical ? dy : dx) < 0;
        }
        l->vertical = vertical;
        l->reverse = reverse;
    }
    g_free(glyphs);
}

static int nearest_line(Document *doc, double x, double y) {
    int nearest = 0;
    double distance = INFINITY;
    for (int i = 0; i < doc->count; i++) {
        PopplerRectangle r = doc->lines[i].box;
        double d = MAX(0, MAX(x - r.x2, r.x1 - x)) + MAX(0, MAX(y - r.y2, r.y1 - y));
        if (d < distance) {
            nearest = i;
            distance = d;
            if (!d) break;
        }
    }
    return nearest;
}

// Ask Poppler for the clipped glyphs rather than counting UTF-8 characters
// or including synthesized spaces beyond the first and last selected glyphs.
static PopplerRectangle selected_box(Document *doc, PopplerRectangle *drag) {
    PopplerRectangle box = { doc->width, doc->height, 0, 0 };
    PopplerRectangle *glyphs;
    guint n;
    if (!poppler_page_get_text_layout_for_area(doc->page, drag, &glyphs, &n)) return box;
    for (guint j = 0; j < n; j++) {
        PopplerRectangle r = glyphs[j];
        if (r.x1 >= r.x2 || r.y1 >= r.y2) continue;
        include_glyph(&box, r);
    }
    g_free(glyphs);
    return box;
}

uint64_t ox_pdf_select(uint64_t handle, uint32_t number, float x0, float y0, float x1, float y1) {
    if (!handle || !number || number > ox_pdf_count(handle)) return 0;
    Document *doc = (Document *)(uintptr_t)handle;
    load_layout(doc, number - 1);
    if (!doc->count) return 0;
    double w = doc->width, h = doc->height;
    int first = nearest_line(doc, x0 * w, y0 * h), last = nearest_line(doc, x1 * w, y1 * h);
    TextLine *a = &doc->lines[first], *b = &doc->lines[last];
    double start = a->vertical ? y0 * h : x0 * w, end = b->vertical ? y1 * h : x1 * w;

    // Multi-line Poppler drags clip the first and last lines as if they ran
    // left-to-right even when rotated. Walk lines in reading order and ask
    // Poppler for each glyph range along its own baseline instead.
    int backward = first > last;
    if (a == b) backward = a->reverse ? start < end : start > end;
    else if (a->vertical && b->vertical && a->box.x1 != b->box.x1)
        backward = a->reverse ? a->box.x1 > b->box.x1 : a->box.x1 < b->box.x1;
    if (backward) {
        int t = first; first = last; last = t;
        double v = start; start = end; end = v;
    }
    Selection *s = g_malloc(sizeof(*s) + (size_t)(abs(first - last) + 1) * 4 * sizeof(float));
    s->count = 0;
    s->text = NULL;
    size_t bytes = 0;
    GString *text = first == last ? NULL : g_string_new(NULL);
    int step = first <= last ? 1 : -1;
    for (int i = first; i != last + step; i += step) {
        TextLine *line = &doc->lines[i];
        PopplerRectangle box = line->box;
        double lo = line->vertical ? box.y1 : box.x1, hi = line->vertical ? box.y2 : box.x2;
        double from = i == first ? CLAMP(start, lo, hi) : (line->reverse ? hi : lo);
        double to = i == last ? CLAMP(end, lo, hi) : (line->reverse ? lo : hi);
        if (from == to) continue;
        double mid = line->vertical ? (box.x1 + box.x2) / 2 : (box.y1 + box.y2) / 2;
        PopplerRectangle drag = line->vertical ? (PopplerRectangle){ mid, from, mid, to }
                                              : (PopplerRectangle){ from, mid, to, mid };
        if (MIN(from, to) > lo || MAX(from, to) < hi) box = selected_box(doc, &drag);
        if (box.x1 >= box.x2 || box.y1 >= box.y2) continue;
        char *part = poppler_page_get_selected_text(doc->page, POPPLER_SELECTION_GLYPH, &drag);
        if (part && *part) {
            add_line(s, box.x1 / w, box.y1 / h, box.x2 / w, box.y2 / h);
            if (!text) {
                bytes = strlen(part);
                s->text = (uint8_t *)part;
                break;
            }
            if (text->len) g_string_append_c(text, '\n');
            g_string_append(text, part);
        }
        g_free(part);
    }
    if (text) {
        bytes = text->len;
        s->text = (uint8_t *)g_string_free(text, FALSE);
    }
    if (!s->count || bytes > UINT32_MAX) {
        ox_pdf_selection_free((uintptr_t)s);
        return 0;
    }
    s->bytes = bytes;
    return (uintptr_t)s;
}
#endif

#include "flatten.h"

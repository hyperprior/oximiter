// Included from flatten.h. Feed only the final pixels to the local Tesseract
// process over stdin; neither the source PDF nor its pathname goes to OCR.
#include <gio/gio.h>
#include <stdio.h>
#include "original_text.h"

static GBytes *recognize_page(cairo_surface_t *image, const FlatPage *p) {
    GSubprocess *ocr = g_subprocess_new(G_SUBPROCESS_FLAGS_STDIN_PIPE | G_SUBPROCESS_FLAGS_STDOUT_PIPE,
        NULL, "tesseract", "stdin", "stdout", "--dpi", "180", "-c", "tessedit_create_tsv=1", NULL);
    if (!ocr) return NULL;
    int width = cairo_image_surface_get_width(image), height = cairo_image_surface_get_height(image);
    int stride = cairo_image_surface_get_stride(image);
    const uint8_t *pixels = cairo_image_surface_get_data(image);
    // PGM is lossless, one byte per pixel. Cairo RGB24 is native-endian xRGB.
    uint8_t *bytes = g_malloc(64 + (size_t)width * height);
    size_t n = snprintf((char *)bytes, 64, "P5\n%d %d\n255\n", width, height);
    uint8_t *gray = bytes + n;
    for (int y = 0; y < height; y++) {
        const uint32_t *row = (const uint32_t *)(pixels + y * stride);
        for (int x = 0; x < width; x++) {
            uint32_t c = row[x];
            bytes[n++] = (77 * ((c >> 16) & 255) + 150 * ((c >> 8) & 255) + 29 * (c & 255)) >> 8;
        }
    }
    // Solid bars can make the layout detector skip adjacent words. Blank
    // them only in the OCR copy, never in the page image saved to the PDF.
    for (size_t i = 0; i < p->length; i += MARK_FLOATS) {
        PixelBox b;
        if (!redaction_box(p, i, &b)) continue;
        for (int y = b.top; y < b.bottom; y++)
            memset(gray + y * width + b.left, 255, b.right - b.left);
    }
    GBytes *input = g_bytes_new_take(bytes, n), *output = NULL;
    gboolean ok = g_subprocess_communicate(ocr, input, NULL, &output, NULL, NULL) && g_subprocess_get_successful(ocr);
    g_bytes_unref(input);
    g_object_unref(ocr);
    if (!ok) g_clear_pointer(&output, g_bytes_unref);
    return output;
}

// The text is behind the opaque raster. Write only fresh Unicode strings,
// never the original content streams, embedded fonts or accessibility data.
static void write_word(cairo_t *pdf, const FlatPage *p, const char *text,
                       double x, double y, double w, double h, double dx, double dy) {
    for (size_t i = 0; i < p->length; i += MARK_FLOATS) {
        PixelBox mask;
        if (redaction_box(p, i, &mask) && x <= mask.right && x + w >= mask.left &&
            y <= mask.bottom && y + h >= mask.top) return;
    }
    cairo_font_extents_t font;
    cairo_text_extents_t word;
    cairo_font_extents(pdf, &font);
    cairo_text_extents(pdf, text, &word);
    if (word.x_advance <= 0 || font.ascent + font.descent <= 0) return;
    cairo_save(pdf);
    if (fabs(dy) > fabs(dx)) {
        cairo_translate(pdf, dy > 0 ? x + w : x, dy > 0 ? y : y + h);
        cairo_rotate(pdf, dy > 0 ? G_PI_2 : -G_PI_2);
        double t = w; w = h; h = t;
    } else if (dx < 0) {
        cairo_translate(pdf, x + w, y + h);
        cairo_rotate(pdf, G_PI);
    } else cairo_translate(pdf, x, y);
    cairo_scale(pdf, w / word.x_advance, h / (font.ascent + font.descent));
    cairo_move_to(pdf, 0, font.ascent);
    cairo_show_text(pdf, text);
    cairo_restore(pdf);
}

// Poppler returns one displayed-crop rectangle per Unicode scalar, including
// whitespace. Never guess offsets after an ambiguous mapping. Suppress the
// whole token for partial masks, ligatures and invalid glyph bounds.
static bool write_original_text(cairo_t *pdf, cairo_surface_t *image, const FlatPage *p,
                                PopplerPage *page, double width, double height) {
    g_autofree char *text = poppler_page_get_text(page);
    if (!text || !*text) return true;
    g_autofree PopplerRectangle *boxes = NULL;
    guint count = 0;
    if (!poppler_page_get_text_layout(page, &boxes, &count) ||
        !g_utf8_validate(text, -1, NULL) || g_utf8_strlen(text, -1) != count) return false;
    const uint8_t *pixels = cairo_image_surface_get_data(image);
    int stride = cairo_image_surface_get_stride(image);
    double sx = p->width / width, sy = p->height / height;
    cairo_save(pdf);
    cairo_select_font_face(pdf, "sans-serif", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
    cairo_set_font_size(pdf, 32);
    char *cursor = text;
    for (guint i = 0; i < count;) {
        if (g_unichar_isspace(g_utf8_get_char(cursor))) { cursor = g_utf8_next_char(cursor); i++; continue; }
        char *start = cursor;
        PopplerRectangle first = boxes[i], box = first;
        bool keep = true;
        do {
            PopplerRectangle r = boxes[i++];
            if (keep && (!g_unichar_isprint(g_utf8_get_char(cursor)) ||
                !glyph_has_ink(pixels, stride, p->width, p->height, r.x1 * sx, r.y1 * sy, r.x2 * sx, r.y2 * sy)))
                keep = false;
            include_glyph(&box, r);
            cursor = g_utf8_next_char(cursor);
        } while (i < count && !g_unichar_isspace(g_utf8_get_char(cursor)));
        if (!keep) continue;
        PopplerRectangle last = boxes[i - 1];
        char saved = *cursor;
        *cursor = 0;
        write_word(pdf, p, start, box.x1 * sx, box.y1 * sy, (box.x2 - box.x1) * sx, (box.y2 - box.y1) * sy,
                   last.x1 + last.x2 - first.x1 - first.x2, last.y1 + last.y2 - first.y1 - first.y2);
        *cursor = saved;
    }
    cairo_restore(pdf);
    return cairo_status(pdf) == CAIRO_STATUS_SUCCESS;
}

static bool write_page_text(cairo_t *pdf, cairo_surface_t *image, const FlatPage *p) {
    GBytes *output = recognize_page(image, p);
    if (!output) return false;
    size_t length = 0;
    char *tsv = g_bytes_unref_to_data(output, &length);
    if (!length || !g_utf8_validate(tsv, length, NULL)) { g_free(tsv); return false; }
    tsv = g_realloc(tsv, length + 1);
    tsv[length] = 0;
    if (!g_str_has_prefix(tsv, "level\tpage_num\t")) { g_free(tsv); return false; }
    // Cairo has no invisible-text operator. Put the recognized words behind
    // the opaque, already-redacted page image, never on top of it.
    cairo_save(pdf);
    cairo_select_font_face(pdf, "sans-serif", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
    cairo_set_font_size(pdf, 32);
    char *next = tsv;
    while (next && *next) {
        char *line = next;
        next = strchr(line, '\n');
        if (next) *next++ = 0;
        if (line[0] != '5' || line[1] != '\t') continue; // TSV level 5 = word
        int x, y, w, h, offset = 0;
        if (sscanf(line, "5\t%*d\t%*d\t%*d\t%*d\t%*d\t%d\t%d\t%d\t%d\t%*s\t%n", &x, &y, &w, &h, &offset) != 4 ||
            !offset || !line[offset] || x < 0 || y < 0 || w <= 0 || h <= 0 || x > p->width - w || y > p->height - h) continue;
        write_word(pdf, p, line + offset, x, y, w, h, 1, 0);
    }
    cairo_restore(pdf);
    g_free(tsv);
    return cairo_status(pdf) == CAIRO_STATUS_SUCCESS;
}

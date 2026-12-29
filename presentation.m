#import <AppKit/AppKit.h>
#include "raster.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <simd/simd.h>

// Blood ui.engine frame ABI. Oximiter uses solid quads, image boxes and text.
// Present these as retained layers instead of allocating a triple-buffered
// Retina drawable and copying the entire window for every caret or page turn.
typedef struct {
    simd_float4 rect, clip;
    uint32_t kind, flags;
    simd_half4 radii, border, fill, stroke, shadow;
} Quad;
typedef struct {
    simd_float4 rect, clip, uv;
    simd_half4 tint;
    uint32_t image, flags;
} Image;
typedef struct {
    simd_float4 rect, clip;
    uint32_t start, length;
    uint16_t size;
    uint8_t face, align, rgba[4];
    simd_float2 shift;
    float loose, fade;
} Run;
typedef struct { simd_float4 rect, radii; } Clip;
_Static_assert(sizeof(Quad) == 80 && sizeof(Image) == 64 && sizeof(Run) == 64 && sizeof(Clip) == 32, "Blood frame layout");

extern void *blood_mac_nswindow(uint64_t host);

// Reapplying the same font and colors invalidates CATextLayer's backing
// store. A page turn should only redraw labels whose text or layout changed.
@interface OXLabel : CALayer {
@public
    Run run;
    simd_float4 resolvedClip;
    CGFloat displayScale;
}
@end
@implementation OXLabel
@end

@interface OXBox : CALayer {
@public
    Quad quad;
}
@end
@implementation OXBox
@end

@interface OXImage : CALayer
@property(nonatomic) uint32_t imageID;
@end
@implementation OXImage
@end

@interface OXCanvas : CALayer
@property(nonatomic) NSMutableDictionary<NSNumber *, id> *images;
@property(nonatomic) NSMutableArray<CALayer *> *boxes, *pages, *labels;
@property(nonatomic) uint32_t nextID;
@end
@implementation OXCanvas
@end

static OXCanvas *canvas(uint64_t host) {
    static char key;
    NSWindow *window = (__bridge NSWindow *)blood_mac_nswindow(host);
    OXCanvas *view = objc_getAssociatedObject(window, &key);
    if (!view) {
        view = [OXCanvas layer];
        view.images = [NSMutableDictionary dictionary];
        view.boxes = [NSMutableArray array];
        view.pages = [NSMutableArray array];
        view.labels = [NSMutableArray array];
        view.geometryFlipped = YES;
        view.zPosition = 1;
        view.masksToBounds = YES;
        [window.contentView.layer addSublayer:view];
        objc_setAssociatedObject(window, &key, view, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return view;
}

// A same-layout turn needs only a surface swap. Do not let the old
// selection or a highlight linger over the incoming page, even for one frame.
void ox_pdf_flip(uint64_t host, uint32_t previous, uint32_t next) {
    @autoreleasepool {
        OXCanvas *view = canvas(host);
        for (OXImage *layer in view.pages) {
            if (layer.imageID != previous) continue;
            for (CALayer *box in view.boxes) {
                if (box.zPosition > layer.zPosition && CGRectIntersectsRect(box.frame, layer.frame)) return;
            }
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            layer.contents = view.images[@(next)];
            layer.imageID = next;
            [CATransaction commit];
            [CATransaction flush];
            return;
        }
    }
}

uint32_t ox_pdf_image(uint64_t host, uint64_t doc, const struct RasterSpec *spec, uint32_t old) {
    @autoreleasepool {
        id surface = CFBridgingRelease(ox_pdf_surface(doc, spec));
        if (!surface) return 0;
        OXCanvas *view = canvas(host);
        uint32_t key = old ?: (view.nextID += 1);
        view.images[@(key)] = surface;
        return key;
    }
}

void ox_pdf_release_image(uint64_t host, uint32_t key) {
    @autoreleasepool { [canvas(host).images removeObjectForKey:@(key)]; }
}

static CGRect rect(simd_float4 v) { return CGRectMake(v.x, v.y, v.z, v.w); }
static CGRect clipped(CGRect box, simd_float4 clip) {
    return simd_any(clip != 0) ? CGRectIntersection(box, rect(clip)) : box;
}

// Blood numbers the normal and overlay layers' draw bands independently.
// Every overlay band must be above every page and its highlight quads.
static CGFloat drawOrder(BOOL overlay, unsigned band, unsigned rank) {
    return 3 * ((overlay ? 256 : 0) + (band & 255)) + rank;
}

static id item(OXCanvas *view, NSMutableArray *pool, Class cls, NSUInteger i, CGFloat z, CGRect frame) {
    if (i == pool.count) {
        CALayer *layer = [cls layer];
        [pool addObject:layer];
        [view addSublayer:layer];
    }
    CALayer *layer = pool[i];
    if (layer.zPosition != z) layer.zPosition = z;
    if (!CGRectEqualToRect(layer.frame, frame)) layer.frame = frame;
    return layer;
}

static void trim(NSMutableArray<CALayer *> *pool, NSUInteger n) {
    while (pool.count > n) {
        [pool.lastObject removeFromSuperlayer];
        [pool removeLastObject];
    }
}

static CGFloat srgb(float x) {
    return x <= 0.0031308f ? 12.92f * x : 1.055f * powf(x, 1.0f/2.4f) - 0.055f;
}

static CGColorRef color(simd_half4 c) {
    if (c.w <= 0) return NULL;
    return [NSColor colorWithSRGBRed:srgb(c.x/c.w) green:srgb(c.y/c.w) blue:srgb(c.z/c.w) alpha:c.w].CGColor;
}

static NSFont *fontForRun(const Run *r) {
    CGFloat size = r->size / 16.0;
    if (r->face == 4) return [NSFont monospacedSystemFontOfSize:size weight:NSFontWeightRegular];
    if (r->face == 6) return [NSFont monospacedDigitSystemFontOfSize:size weight:NSFontWeightRegular];
    CGFloat weight = r->face == 1 ? NSFontWeightMedium : r->face == 2 ? NSFontWeightSemibold :
                     r->face == 3 ? NSFontWeightBold : r->face == 5 ? NSFontWeightLight : NSFontWeightRegular;
    return [NSFont systemFontOfSize:size weight:weight];
}

void ox_pdf_present(uint64_t host, const Quad *quads, size_t nq, const Image *images, size_t ni,
                    const Run *runs, size_t nr, const uint8_t *bytes, size_t length,
                    const Clip *clips, size_t nc) {
    @autoreleasepool {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        OXCanvas *view = canvas(host);
        if (!CGRectEqualToRect(view.frame, view.superlayer.bounds)) view.frame = view.superlayer.bounds;
        CGFloat scale = view.superlayer.contentsScale;
        NSUInteger used = 0;
        for (size_t i = 0; i < nq; i++) {
            const Quad *q = &quads[i];
            CGRect box = clipped(rect(q->rect), q->clip);
            if (CGRectIsEmpty(box)) continue;
            OXBox *layer = item(view, view.boxes, OXBox.class, used++, drawOrder(q->flags & 4, q->flags >> 8, 0), box);
            if (memcmp(&layer->quad, q, sizeof(*q)) == 0) continue;
            layer->quad = *q;
            layer.backgroundColor = color(q->fill);
            layer.cornerRadius = q->radii.x;
            layer.borderWidth = q->border.x;
            layer.borderColor = color(q->stroke);
        }
        trim(view.boxes, used);
        used = 0;
        for (size_t i = 0; i < ni; i++) {
            const Image *im = &images[i];
            CGRect full = rect(im->rect), box = clipped(full, im->clip);
            if (CGRectIsEmpty(box)) continue;
            OXImage *layer = item(view, view.pages, OXImage.class, used++, drawOrder(im->flags & 4, im->flags >> 8, 1), box);
            layer.imageID = im->image;
            id surface = view.images[@(im->image)];
            if (layer.contents != surface) layer.contents = surface;
            layer.contentsRect = CGRectMake((box.origin.x-full.origin.x)/full.size.width,
                                            (box.origin.y-full.origin.y)/full.size.height,
                                            box.size.width/full.size.width, box.size.height/full.size.height);
        }
        trim(view.pages, used);
        used = 0;
        for (size_t i = 0; i < nr; i++) {
            const Run *r = &runs[i];
            if (!r->length || (size_t)r->start + r->length > length) continue;
            simd_float4 clip = r->clip;
            unsigned band = 0;
            if (r->align & 64) {
                simd_uint4 meta;
                memcpy(&meta, &clip, sizeof(meta));
                if (r->align & 8) band = meta.y & 255;
                clip = meta.x < nc ? clips[meta.x].rect : (simd_float4){0};
            }
            OXLabel *container = used < view.labels.count ? (OXLabel *)view.labels[used] : nil;
            NSString *text = [[NSString alloc] initWithBytes:bytes+r->start length:r->length encoding:NSUTF8StringEncoding];
            if (container && container->displayScale == scale && simd_all(container->resolvedClip == clip) &&
                memcmp(&container->run, r, sizeof(*r)) == 0) {
                CATextLayer *label = (CATextLayer *)container.sublayers.firstObject;
                if (![label.string isEqual:text]) label.string = text;
                used++;
                continue;
            }
            NSFont *font = fontForRun(r);
            CGRect full = CGRectOffset(rect(r->rect), r->shift.x, r->shift.y);
            CGFloat height = ceil(font.ascender - font.descender + font.leading);
            BOOL wrap = full.size.height > font.pointSize * 2.2;
            if (!wrap) {
                full.origin.y = round((CGRectGetMidY(full) - height/2) * scale) / scale;
                full.size.height = height + 1;
            }
            full.size.width = ceil(full.size.width) + 1;
            CGRect box = clipped(full, clip);
            if (CGRectIsEmpty(box)) continue;
            container = item(view, view.labels, OXLabel.class, used++, drawOrder(r->align & 128, band, 2), box);
            container->run = *r;
            container->resolvedClip = clip;
            container->displayScale = scale;
            CATextLayer *label = (CATextLayer *)container.sublayers.firstObject;
            if (!label) {
                container.masksToBounds = YES;
                label = [CATextLayer layer];
                [container addSublayer:label];
            }
            label.frame = CGRectOffset(full, -box.origin.x, -box.origin.y);
            label.contentsScale = scale;
            label.wrapped = wrap;
            label.alignmentMode = (r->align & 3) == 1 ? kCAAlignmentCenter : (r->align & 3) == 2 ? kCAAlignmentRight : kCAAlignmentLeft;
            label.font = (__bridge CFTypeRef)font;
            label.fontSize = font.pointSize;
            const uint8_t *c = r->rgba;
            label.foregroundColor = [NSColor colorWithSRGBRed:c[0]/255. green:c[1]/255. blue:c[2]/255. alpha:c[3]/255.].CGColor;
            if (![label.string isEqual:text]) label.string = text;
        }
        trim(view.labels, used);
        [CATransaction commit];
        [CATransaction flush];
    }
}

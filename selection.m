#include "index.h"
#import <PDFKit/PDFKit.h>
#import <AppKit/AppKit.h>
#include <copyfile.h>
#include <fcntl.h>
#include <unistd.h>
#include "raster.h"
#import <objc/runtime.h>
#include <sys/mman.h>

extern CGAffineTransform ox_display_transform(CGPDFPageRef page);
extern void *ox_selection_alloc(size_t bytes, size_t lines, uint8_t **text);
extern uint32_t ox_selection_line(void *selection, CGRect r);

// The window and its visible page layers share this backing store.
IOSurfaceRef ox_create_surface(uint32_t width, uint32_t height) {
    @autoreleasepool {
        return IOSurfaceCreate((__bridge CFDictionaryRef)@{
            (__bridge NSString *)kIOSurfaceWidth: @(width),
            (__bridge NSString *)kIOSurfaceHeight: @(height),
            (__bridge NSString *)kIOSurfaceBytesPerElement: @4,
            (__bridge NSString *)kIOSurfaceBytesPerRow: @(IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, 4 * width)),
            (__bridge NSString *)kIOSurfacePixelFormat: @((uint32_t)'BGRA'),
        });
    }
}

// A document owns its mapping and its speculative surfaces. Neither the
// lookahead queue nor the text cache retains PDFKit glyph geometry.
@interface OXDocumentCache : NSObject
@property(nonatomic) NSData *data;
@property(nonatomic) NSCache<NSNumber *, NSString *> *text;
@property(nonatomic) dispatch_queue_t queue;
@property(nonatomic) PDFDocument *rasterReader; // accessed only on queue
@property(nonatomic) NSMutableDictionary<NSData *, id> *prepared;
@end
@implementation OXDocumentCache
@end
static char cacheKey;

static OXDocumentCache *document_cache(uint64_t handle) {
    return objc_getAssociatedObject((__bridge PDFDocument *)(void *)(uintptr_t)handle, &cacheKey);
}

// Map the descriptor already opened by Blood, not a path that could have
// changed. PDFKit retains the data, so the mapping lives as long as needed.
static NSData *mapped_data(int fd, uint64_t length) {
    void *mapping = mmap(NULL, length, PROT_READ, MAP_PRIVATE, fd, 0);
    if (mapping == MAP_FAILED) return nil;
    return [[NSData alloc] initWithBytesNoCopy:mapping length:length
                                    deallocator:^(void *p, NSUInteger n) { munmap(p, n); }];
}

static PDFDocument *reader_document(NSData *data) {
    PDFDocument *doc = [[PDFDocument alloc] initWithData:data];
    if (!doc.documentRef || (doc.isLocked && ![doc unlockWithPassword:@""])) return nil;
    return doc;
}

uint64_t ox_pdf_open(int32_t fd, uint64_t length) {
    @autoreleasepool {
        NSData *data = mapped_data(fd, length);
        PDFDocument *doc = data ? reader_document(data) : nil;
        if (!doc) return 0;
        OXDocumentCache *source = [OXDocumentCache new];
        source.data = data;
        source.text = [NSCache new];
        source.text.totalCostLimit = 2 * 1024 * 1024;
        source.text.countLimit = 512;
        source.queue = dispatch_queue_create("oximiter.prefetch", DISPATCH_QUEUE_SERIAL);
        objc_setAssociatedObject(doc, &cacheKey, source, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return (uintptr_t)(__bridge_retained void *)doc;
    }
}

CGPDFDocumentRef ox_document_ref(uint64_t handle) {
    return [(__bridge PDFDocument *)(void *)(uintptr_t)handle documentRef];
}

void ox_pdf_close(uint64_t handle) {
    @autoreleasepool {
        OXDocumentCache *source = document_cache(handle);
        @synchronized (source) { source.prepared = nil; }
        (void)(__bridge_transfer PDFDocument *)(void *)(uintptr_t)handle;
    }
}

// Only the current prediction may publish results. Never wait for a page on
// the UI thread: a late, dropped or failed prediction is just a cache miss.
void ox_pdf_prefetch(uint64_t handle, const RasterSpec *specs, size_t count) {
    @autoreleasepool {
        OXDocumentCache *cache = document_cache(handle);
        NSMutableDictionary *plan = count ? [NSMutableDictionary dictionary] : nil;
        @synchronized (cache) { cache.prepared = plan; }
        if (!count) return;
        NSData *copy = [NSData dataWithBytes:specs length:count * sizeof(*specs)];
        // A held arrow can repeat in less than two display frames. Start
        // after submission, and discard superseded work on the serial queue.
        dispatch_async(cache.queue, ^{
            @autoreleasepool {
                @synchronized (cache) { if (cache.prepared != plan) return; }
                if (!cache.rasterReader) cache.rasterReader = reader_document(cache.data);
                PDFDocument *reader = cache.rasterReader;
                if (!reader) return;
                const RasterSpec *items = copy.bytes;
                size_t remaining = 8 * 1024 * 1024;
                for (size_t i = 0; i < count; i++) {
                    const RasterSpec *spec = items + i;
                    size_t cost = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, 4 * spec->width) * spec->height;
                    if (cost > remaining) continue;
                    remaining -= cost;
                    id surface = CFBridgingRelease(ox_render_surface((uintptr_t)(__bridge void *)reader, spec));
                    @synchronized (cache) {
                        if (cache.prepared != plan) return;
                        if (surface) plan[[NSData dataWithBytes:spec length:sizeof(*spec)]] = surface;
                    }
                }
            }
        });
    }
}

IOSurfaceRef ox_pdf_surface(uint64_t handle, const RasterSpec *spec) {
    OXDocumentCache *cache = document_cache(handle);
    @synchronized (cache) {
        if (cache.prepared.count) {
            NSData *key = [NSData dataWithBytes:spec length:sizeof(*spec)];
            id hit = cache.prepared[key];
            if (hit) {
                [cache.prepared removeObjectForKey:key];
                return (IOSurfaceRef)CFBridgingRetain(hit);
            }
        }
    }
    return ox_render_surface(handle, spec);
}

static uint64_t page_matches(NSString *text, NSString *term, PDFPage *page, float *rects, size_t capacity);

// Amortize PDFKit setup across several pages per worker, then release its
// glyph caches. Never access the rendering document from a background queue.
void ox_extract_batch(int fd, uint64_t length, uint32_t first, unsigned count,
                      PageText *text, const atomic_bool *cancelled) {
    @autoreleasepool {
        NSData *data = mapped_data(fd, length);
        if (!data) return;
        size_t lanes = MIN(count, 4);
        dispatch_apply(lanes, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t lane) {
            @autoreleasepool {
                PDFDocument *pdf = reader_document(data);
                if (!pdf) return;
                for (unsigned i = lane; i < count && !atomic_load(cancelled); i += lanes) {
                    @autoreleasepool {
                        PDFPage *page = [pdf pageAtIndex:first - 1 + i];
                        if (!page) return;
                        NSString *s = page.string ?: @"";
                        size_t size = [s lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
                        char *bytes = malloc(size + 1);
                        if (!bytes) return;
                        if (![s getCString:bytes maxLength:size + 1 encoding:NSUTF8StringEncoding]) {
                            free(bytes);
                            return;
                        }
                        text[i] = (PageText){bytes, size};
                    }
                }
            }
        });
    }
}

uint64_t ox_unicode_hits(uint64_t doc, uint32_t page, const char *bytes, size_t size,
                         const char *query, size_t length) {
    (void)doc;
    (void)page;
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytesNoCopy:(void *)bytes length:size
                                                  encoding:NSUTF8StringEncoding freeWhenDone:NO];
        NSString *term = [[NSString alloc] initWithBytesNoCopy:(void *)query length:length - 1
                                                     encoding:NSUTF8StringEncoding freeWhenDone:NO];
        return page_matches(s, term, nil, NULL, 0);
    }
}

// Independent PDFKit documents share the file mapping, not PDFKit's mutable
// page and text caches. Drop the worker documents at the end of each batch.
void ox_pdf_counts(uint64_t handle, uint32_t first, const uint8_t *query, size_t length,
                   uint64_t *counts, size_t pages) {
    @autoreleasepool {
        OXDocumentCache *source = document_cache(handle);
        NSCache *cache = source.text;
        NSString *term = [[NSString alloc] initWithBytesNoCopy:(void *)query length:length - 1
                                                     encoding:NSUTF8StringEncoding freeWhenDone:NO];
        // One reader per lane, created only on a cache miss. dispatch_apply
        // joins before returning the borrowed query and output slice to Blood.
        size_t lanes = MIN(pages, 4);
        dispatch_apply(lanes, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t lane) {
            @autoreleasepool {
                PDFDocument *reader = nil;
                for (size_t i = lane; i < pages; i += lanes) {
                    NSNumber *key = @(first - 1 + i);
                    NSString *text = [cache objectForKey:key];
                    if (!text) {
                        if (!reader) reader = reader_document(source.data);
                        text = [reader pageAtIndex:key.unsignedIntegerValue].string ?: @"";
                        [cache setObject:text forKey:key cost:2 * text.length];
                    }
                    counts[i] = page_matches(text, term, nil, NULL, 0);
                }
            }
        });
    }
}

// Count without materializing selections. Only the page being visited needs
// glyph geometry; PDFKit and NSString both index the page in UTF-16 units.
uint64_t ox_pdf_find(uint64_t handle, uint32_t number, const uint8_t *query, size_t length,
                     float *rects, size_t capacity) {
    @autoreleasepool {
        PDFDocument *doc = (__bridge PDFDocument *)(void *)(uintptr_t)handle;
        if (!number || number > doc.pageCount || length <= 1) return 0;
        PDFPage *page = [doc pageAtIndex:number - 1];
        NSString *term = [[NSString alloc] initWithBytesNoCopy:(void *)query length:length - 1
                                                     encoding:NSUTF8StringEncoding freeWhenDone:NO];
        return page_matches(page.string, term, page, rects, capacity);
    }
}

static uint64_t page_matches(NSString *text, NSString *term, PDFPage *page, float *rects, size_t capacity) {
    @autoreleasepool {
        if (!text.length || !term.length || (capacity && !page.pageRef)) return 0;
        CGAffineTransform display;
        if (capacity) display = ox_display_transform(page.pageRef);
        NSUInteger start = 0, count = 0;
        while (start < text.length) {
            NSRange hit = [text rangeOfString:term options:NSCaseInsensitiveSearch
                                        range:NSMakeRange(start, text.length - start)];
            if (hit.location == NSNotFound || !hit.length) break;
            if (count < capacity / 4) {
                @autoreleasepool {
                    PDFSelection *selection = [page selectionForRange:hit];
                    CGRect r = CGRectApplyAffineTransform([selection boundsForPage:page], display);
                    float *box = rects + count * 4;
                    box[0] = r.origin.x;
                    box[1] = r.origin.y;
                    box[2] = r.size.width;
                    box[3] = r.size.height;
                }
            }
            count++;
            start = NSMaxRange(hit);
        }
        return count;
    }
}

static BOOL web_url(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString;
    return url.host.length && ([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"]);
}

int32_t ox_pdf_web(const uint8_t *bytes, size_t length) {
    @autoreleasepool {
        NSString *text = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
        NSURL *url = text ? [NSURL URLWithString:text] : nil;
        return web_url(url) && [NSWorkspace.sharedWorkspace openURL:url];
    }
}

// The first two floats locate the destination, the remaining four are the
// normalized source hit box so motion within a tiny link keeps its preview.
// Small footnote links can sit inside a second, paragraph-sized link.
int64_t ox_pdf_link(uint64_t handle, uint32_t number, float x, float y, float *point,
                    uint8_t *url, size_t capacity) {
    @autoreleasepool {
        PDFDocument *doc = (__bridge PDFDocument *)(void *)(uintptr_t)handle;
        if (!number || number > doc.pageCount) return 0;
        PDFPage *page = [doc pageAtIndex:number - 1];
        if (!page.pageRef) return 0;
        CGPoint tap = CGPointApplyAffineTransform(CGPointMake(x, y),
            CGAffineTransformInvert(ox_display_transform(page.pageRef)));
        PDFAnnotation *link = nil;
        CGFloat best = CGFLOAT_MAX;
        for (PDFAnnotation *a in page.annotations) {
            // PDFKit reports "Link" here, not the PDF name "/Link".
            if (![a.type isEqualToString:@"Link"] || !a.shouldDisplay) continue;
            CGRect r = a.bounds;
            CGFloat area = r.size.width * r.size.height;
            if (area < best && CGRectContainsPoint(r, tap)) {
                best = area;
                link = a;
            }
        }
        if (!link) return 0;
        PDFAction *action = link.action;
        if ([action isKindOfClass:PDFActionURL.class]) {
            if (!capacity) return -2;
            NSURL *target = ((PDFActionURL *)action).URL;
            if (!web_url(target) || ![target.absoluteString getCString:(char *)url maxLength:capacity
                                                            encoding:NSUTF8StringEncoding]) return -1;
            return -2;
        }
        PDFDestination *dest = [action isKindOfClass:PDFActionGoTo.class]
            ? ((PDFActionGoTo *)action).destination : link.destination;
        PDFPage *target = dest.page;
        if (!target.pageRef) return -1;
        NSUInteger index = [doc indexForPage:target];
        if (index >= doc.pageCount) return -1;
        CGPoint p = dest.point;
        CGRect crop = [target boundsForBox:kPDFDisplayBoxCropBox];
        if (p.x == kPDFDestinationUnspecifiedValue) p.x = CGRectGetMinX(crop);
        if (p.y == kPDFDestinationUnspecifiedValue) p.y = CGRectGetMaxY(crop);
        p = CGPointApplyAffineTransform(p, ox_display_transform(target.pageRef));
        point[0] = fmin(1, fmax(0, p.x));
        point[1] = fmin(1, fmax(0, p.y));
        CGRect hit = CGRectApplyAffineTransform(link.bounds, ox_display_transform(page.pageRef));
        point[2] = hit.origin.x;
        point[3] = hit.origin.y;
        point[4] = hit.size.width;
        point[5] = hit.size.height;
        return (int64_t)index + 1;
    }
}

// Edit a separate PDFKit document: the visible PDF and its indexing and
// prefetch workers must retain the original page numbering until handoff.
int32_t ox_pdf_delete(uint64_t handle, int32_t source, int32_t output, uint32_t first, uint32_t last) {
    (void)source;
    @autoreleasepool {
        PDFDocument *copy = reader_document(document_cache(handle).data);
        if (!first || last < first || last > copy.pageCount || last - first + 1 >= copy.pageCount ||
            copy.isEncrypted || !copy.allowsDocumentAssembly) return 0;
        for (NSUInteger page = last; page >= first; --page) [copy removePageAtIndex:page - 1];
        // Write to disk rather than materializing the entire output as NSData.
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *dir = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                       appropriateForURL:fm.temporaryDirectory create:YES error:nil];
        if (!dir) return 0;
        NSURL *url = [dir URLByAppendingPathComponent:@"edited.pdf"];
        BOOL ok = NO;
        if ([copy writeToURL:url]) {
            int fd = open(url.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
            if (fd >= 0) {
                ok = fcopyfile(fd, output, NULL, COPYFILE_DATA) == 0;
                close(fd);
            }
        }
        [fm removeItemAtURL:dir error:nil];
        return ok;
    }
}

uint64_t ox_pdf_select(uint64_t handle, uint32_t number, float x0, float y0, float x1, float y1) {
    @autoreleasepool {
        PDFDocument *doc = (__bridge PDFDocument *)(void *)(uintptr_t)handle;
        if (!number || number > doc.pageCount) return 0;
        PDFPage *page = [doc pageAtIndex:number - 1];
        if (!page.pageRef) return 0;
        CGAffineTransform display = ox_display_transform(page.pageRef);
        CGAffineTransform user = CGAffineTransformInvert(display);
        CGPoint start = CGPointApplyAffineTransform(CGPointMake(x0, y0), user);
        CGPoint end = CGPointApplyAffineTransform(CGPointMake(x1, y1), user);
        PDFSelection *range = [page selectionFromPoint:start toPoint:end];
        NSString *string = range.string;
        NSUInteger bytes = [string lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (!bytes) return 0;
        NSArray<PDFSelection *> *lines = range.selectionsByLine;
        uint8_t *text;
        void *selection = ox_selection_alloc(bytes, lines.count, &text);
        if (!selection) return 0;
        if (![string getBytes:text maxLength:bytes usedLength:NULL encoding:NSUTF8StringEncoding
                      options:0 range:NSMakeRange(0, string.length) remainingRange:NULL]) {
            free(selection);
            return 0;
        }
        uint32_t count = 0;
        for (PDFSelection *line in lines) {
            CGRect box = CGRectApplyAffineTransform([line boundsForPage:page], display);
            count = ox_selection_line(selection, box);
        }
        if (!count) {
            free(selection);
            return 0;
        }
        return (uintptr_t)selection;
    }
}

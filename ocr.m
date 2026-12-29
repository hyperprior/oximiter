#import "ocr.h"
#import <CoreText/CoreText.h>
#import <Vision/Vision.h>

// Leave word positions intact so dragging across the visible image selects
// just the corresponding text, even on pages with rotated source transforms.
static void write_word(CGContextRef pdf, NSString *word, CGRect box, NSDictionary *attributes) {
    NSAttributedString *string = [[NSAttributedString alloc] initWithString:word attributes:attributes];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)string);
    CGFloat ascent, descent;
    double width = CTLineGetTypographicBounds(line, &ascent, &descent, NULL);
    if (width > 0 && ascent + descent > 0) {
        CGContextSaveGState(pdf);
        CGContextTranslateCTM(pdf, box.origin.x, box.origin.y);
        CGContextScaleCTM(pdf, box.size.width / width, box.size.height / (ascent + descent));
        CGContextSetTextMatrix(pdf, CGAffineTransformIdentity);
        CGContextSetTextPosition(pdf, 0, descent);
        CGContextSetTextDrawingMode(pdf, kCGTextInvisible);
        CTLineDraw(line, pdf);
        CGContextRestoreGState(pdf);
    }
    CFRelease(line);
}

// OCR may mistake a black bar for a glyph or merge it with adjacent words.
// Work from the already-redacted bitmap; the output image remains untouched.
static CGImageRef recognition_image(CGImageRef image, const CGRect *exclusions, size_t count) {
    if (!count) return CGImageRetain(image);
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef ctx = CGBitmapContextCreate(NULL, width, height, 8, 0, gray, kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    if (!ctx) return NULL;
    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), image);
    CGContextTranslateCTM(ctx, 0, height);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextSetGrayFillColor(ctx, 1, 1);
    CGContextFillRects(ctx, exclusions, count);
    CGImageRef result = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return result;
}

bool ox_write_recognized_text(CGContextRef pdf, CGImageRef image, CGRect bounds,
                              const CGRect *exclusions, size_t count) {
    @autoreleasepool {
        VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        request.usesLanguageCorrection = NO;
        if (@available(macOS 13, iOS 16, *)) request.automaticallyDetectsLanguage = YES;
        CGImageRef input = recognition_image(image, exclusions, count);
        if (!input) return false;
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:input options:@{}];
        CGImageRelease(input);
        if (![handler performRequests:@[request] error:nil]) return false;
        CGFloat width = CGImageGetWidth(image), height = CGImageGetHeight(image);
        CTFontRef font = CTFontCreateWithName(CFSTR("Helvetica"), 24, NULL);
        NSDictionary *attributes = @{ (__bridge NSString *)kCTFontAttributeName: (__bridge id)font };
        CFRelease(font);
        for (VNRecognizedTextObservation *observation in request.results) {
            VNRecognizedText *text = [observation topCandidates:1].firstObject;
            NSString *line = text.string;
            // Split on whitespace, not punctuation: selection should retain
            // dates, decimal points and other parts of a recognized token.
            NSCharacterSet *spaces = NSCharacterSet.whitespaceAndNewlineCharacterSet;
            NSUInteger start = 0;
            while (start < line.length) {
                NSRange rest = NSMakeRange(start, line.length - start);
                NSUInteger end = [line rangeOfCharacterFromSet:spaces options:0 range:rest].location;
                if (end == NSNotFound) end = line.length;
                NSRange range = NSMakeRange(start, end - start);
                start = end + 1;
                if (!range.length) continue;
                VNRectangleObservation *word = [text boundingBoxForRange:range error:nil];
                if (!word) continue;
                CGRect box = CGRectIntersection(word.boundingBox, CGRectMake(0, 0, 1, 1));
                if (CGRectIsEmpty(box)) continue;
                CGRect pixels = CGRectMake(box.origin.x * width, (1 - CGRectGetMaxY(box)) * height,
                                           box.size.width * width, box.size.height * height);
                bool overlaps = false;
                for (size_t i = 0; i < count; i++) {
                    if (CGRectIntersectsRect(pixels, exclusions[i])) { overlaps = true; break; }
                }
                if (overlaps) continue;
                CGRect dest = CGRectMake(bounds.origin.x + box.origin.x * bounds.size.width,
                                         bounds.origin.y + box.origin.y * bounds.size.height,
                                         box.size.width * bounds.size.width, box.size.height * bounds.size.height);
                write_word(pdf, [line substringWithRange:range], dest, attributes);
            }
        }
        return true;
    }
}

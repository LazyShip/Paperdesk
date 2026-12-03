#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <PDFKit/PDFKit.h>
#import <sqlite3.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
#import <sys/resource.h>

enum {
    PreviewBadArguments = 2,
    PreviewNotFound,
    PreviewUnreadable,
    PreviewBadPage,
    PreviewFailed,
    PreviewTooLong,
};

static size_t ReadPDFBytes(void *info, void *buffer, off_t position, size_t count) {
    sqlite3_blob *blob = info;
    int length = sqlite3_blob_bytes(blob);
    if (position < 0 || position >= length || !count) return 0;
    size_t available = (size_t)(length - position);
    size_t bytes = MIN(count, available);
    return sqlite3_blob_read(blob, buffer, (int)bytes, (int)position) == SQLITE_OK ? bytes : 0;
}

static BOOL ReadInteger(const char *value, long long minimum, long long maximum, long long *output) {
    if (!value[0] || [@(value) rangeOfString:@"^[0-9]+$" options:NSRegularExpressionSearch].location == NSNotFound) return NO;
    char *end = NULL;
    long long result = strtoll(value, &end, 10);
    if (*end || result < minimum || result > maximum) return NO;
    *output = result;
    return YES;
}

static CGSize PageSize(CGPDFPageRef page) {
    if (!page) return CGSizeZero;
    CGRect media = CGPDFPageGetBoxRect(page, kCGPDFMediaBox);
    CGRect crop = CGPDFPageGetBoxRect(page, kCGPDFCropBox);
    crop = CGRectIsNull(crop) ? media : CGRectIntersection(crop, media);
    CGFloat width = CGRectGetWidth(crop);
    CGFloat height = CGRectGetHeight(crop);
    if (!isfinite(width) || !isfinite(height) ||
        !isfinite(crop.origin.x) || !isfinite(crop.origin.y) ||
        width < 1 || width > 1.0e7 || height < 1 || height > 1.0e7) {
        return CGSizeZero;
    }
    int rotation = CGPDFPageGetRotationAngle(page);
    if (rotation % 180 != 0) {
        CGFloat swap = width;
        width = height;
        height = swap;
    }
    return CGSizeMake(width, height);
}

static CGSize PreviewSize(CGSize pageSize) {
    if (CGSizeEqualToSize(pageSize, CGSizeZero)) return CGSizeZero;
    CGFloat scale = 2000.0 / MAX(pageSize.width, pageSize.height);
    return CGSizeMake(MAX(1, round(pageSize.width * scale)), MAX(1, round(pageSize.height * scale)));
}

static CGFloat BodyFontPoints(sqlite3_blob *blob) {
    static const CGFloat fallback = 10.5;
    int length = sqlite3_blob_bytes(blob);
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)length];
    if (!data || sqlite3_blob_read(blob, data.mutableBytes, length, 0) != SQLITE_OK) return fallback;

    PDFDocument *document = [[PDFDocument alloc] initWithData:data];
    NSUInteger pageCount = document.pageCount;
    if (!pageCount || document.isLocked) return fallback;

    const NSUInteger indices[] = {MIN(1, pageCount - 1), pageCount / 2, MIN(2, pageCount - 1), 0};
    NSUInteger hist[49] = {0};
    NSUInteger *weights = hist;
    NSCharacterSet *letters = NSCharacterSet.letterCharacterSet;
    NSMutableIndexSet *seen = [NSMutableIndexSet indexSet];
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 0.75;
    for (NSUInteger i = 0; i < sizeof(indices) / sizeof(indices[0]); i++) {
        if (NSProcessInfo.processInfo.systemUptime > deadline) break;
        NSUInteger index = indices[i];
        if ([seen containsIndex:index]) continue;
        [seen addIndex:index];
        @autoreleasepool {
            NSAttributedString *attributed = [document pageAtIndex:index].attributedString;
            NSString *string = attributed.string;
            NSUInteger count = MIN(attributed.length, 16000);
            if (!count) continue;
            [attributed enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, count)
                                    options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
                if (![value isKindOfClass:NSFont.class]) return;
                CGFloat points = [value pointSize];
                if (!isfinite(points) || points < 6 || points > 24) return;
                NSUInteger bucket = (NSUInteger)round(points * 2);
                for (NSUInteger position = range.location; position < NSMaxRange(range); position++) {
                    if ([letters characterIsMember:[string characterAtIndex:position]]) weights[bucket]++;
                }
            }];
        }
    }

    NSUInteger strongest = 0;
    NSUInteger mostLetters = 0;
    const NSUInteger lastBucket = sizeof(hist) / sizeof(hist[0]) - 1;
    for (NSUInteger bucket = 12; bucket <= lastBucket; bucket++) {
        if (hist[bucket] > mostLetters) {
            strongest = bucket;
            mostLetters = hist[bucket];
        }
    }
    return mostLetters >= 24 ? strongest / 2.0 : fallback;
}

static NSData *LayoutForDocument(CGPDFDocumentRef document, sqlite3_blob *blob) {
    size_t pageCount = CGPDFDocumentGetNumberOfPages(document);
    NSMutableArray *sizes = [NSMutableArray arrayWithCapacity:pageCount];
    NSMutableArray *points = [NSMutableArray arrayWithCapacity:pageCount];
    for (size_t pageNumber = 1; pageNumber <= pageCount; pageNumber++) {
        CGSize physical = PageSize(CGPDFDocumentGetPage(document, pageNumber));
        CGSize size = PreviewSize(physical);
        if (CGSizeEqualToSize(size, CGSizeZero)) {
            [sizes addObject:NSNull.null];
            [points addObject:NSNull.null];
        } else {
            [sizes addObject:@[@((NSUInteger)size.width), @((NSUInteger)size.height)]];
            [points addObject:@[@(physical.width), @(physical.height)]];
        }
    }
    CGFloat bodyPoints = 10.5;
    @try {
        bodyPoints = BodyFontPoints(blob);
    } @catch (NSException *exception) {
        // Keep preview geometry available when embedded font data cannot be inspected.
    }
    NSDictionary *layout = @{@"page_sizes": sizes, @"page_points": points, @"body_font_pt": @(bodyPoints)};
    return [NSJSONSerialization dataWithJSONObject:layout options:0 error:NULL];
}

static NSData *PNGForPage(CGPDFPageRef page) {
    CGSize points = PageSize(page);
    CGSize size = PreviewSize(points);
    if (CGSizeEqualToSize(size, CGSizeZero)) return nil;
    CGColorSpaceRef color = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!color) return nil;
    CGContextRef context = CGBitmapContextCreate(NULL, size.width, size.height, 8, 0, color, kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(color);
    if (!context) return nil;
    CGRect frame = CGRectMake(0, 0, size.width, size.height);
    CGContextSetRGBFillColor(context, 1, 1, 1, 1);
    CGContextFillRect(context, frame);
    CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
    CGContextClipToRect(context, frame);
    // The page transform scales down only. Map page points to pixels separately.
    CGContextScaleCTM(context, size.width / points.width, size.height / points.height);
    CGRect pageFrame = CGRectMake(0, 0, points.width, points.height);
    CGContextConcatCTM(context, CGPDFPageGetDrawingTransform(page, kCGPDFCropBox, pageFrame, 0, true));
    CGContextDrawPDFPage(context, page);
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    if (!image) return nil;
    NSMutableData *png = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)png, CFSTR("public.png"), 1, NULL);
    if (!destination) {
        CGImageRelease(image);
        return nil;
    }
    CGImageDestinationAddImage(destination, image, NULL);
    BOOL encoded = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    CGImageRelease(image);
    return encoded ? png : nil;
}

static int Render(sqlite3_blob *blob, long long pageNumber, BOOL showLayout) {
    int length = sqlite3_blob_bytes(blob);
    if (length <= 0 || length > 40 * 1024 * 1024) return PreviewUnreadable;
    CGDataProviderDirectCallbacks callbacks = { .version = 0, .getBytesAtPosition = ReadPDFBytes };
    CGDataProviderRef provider = CGDataProviderCreateDirect(blob, length, &callbacks);
    if (!provider) return PreviewFailed;
    CGPDFDocumentRef document = CGPDFDocumentCreateWithProvider(provider);
    CGDataProviderRelease(provider);
    if (!document) return PreviewUnreadable;
    int status = 0;
    NSData *output = nil;
    size_t pages = CGPDFDocumentGetNumberOfPages(document);
    if (CGPDFDocumentIsEncrypted(document) && !CGPDFDocumentIsUnlocked(document)) status = PreviewUnreadable;
    else if (!pages || pages > 500) status = PreviewTooLong;
    else if (!showLayout && (size_t)pageNumber > pages) status = PreviewBadPage;
    else output = showLayout ? LayoutForDocument(document, blob) : PNGForPage(CGPDFDocumentGetPage(document, (size_t)pageNumber));
    CGPDFDocumentRelease(document);
    if (status) return status;
    if (!output.length || fwrite(output.bytes, 1, output.length, stdout) != output.length || fflush(stdout) == EOF) {
        return PreviewFailed;
    }
    return 0;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 4) return PreviewBadArguments;
        long long paperID = 0;
        long long pageNumber = 0;
        BOOL showLayout = strcmp(argv[3], "layout") == 0;
        if (!ReadInteger(argv[2], 1, 999999999999999LL, &paperID) ||
            (!showLayout && !ReadInteger(argv[3], 1, 500, &pageNumber))) return PreviewBadArguments;
        const struct rlimit cpu = { .rlim_cur = 8, .rlim_max = 9 };
        const struct rlimit output = { .rlim_cur = 16 * 1024 * 1024, .rlim_max = 16 * 1024 * 1024 };
        setrlimit(RLIMIT_CPU, &cpu);
        setrlimit(RLIMIT_FSIZE, &output);
        sqlite3 *db = NULL;
        sqlite3_blob *blob = NULL;
        int status = PreviewFailed;
        if (sqlite3_open_v2(argv[1], &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, NULL) == SQLITE_OK) {
            sqlite3_busy_timeout(db, 2000);
            int result = sqlite3_blob_open(db, "main", "papers", "pdf", paperID, 0, &blob);
            if (result == SQLITE_OK) status = Render(blob, pageNumber, showLayout);
            else if (result == SQLITE_ERROR) status = PreviewNotFound;
        }
        if (blob) sqlite3_blob_close(blob);
        if (db) sqlite3_close(db);
        return status;
    }
}

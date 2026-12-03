#import <AppKit/AppKit.h>
#import <PDFKit/PDFKit.h>
#import <Vision/Vision.h>
#import "layout_regions.h"
#import "layout_tables.h"
#import "ligatures.h"

static void fail(NSString *message) {
    fprintf(stderr, "%s\n", message.UTF8String);
    exit(1);
}

static NSDictionary *titleLine(NSString *text, CGFloat size, NSRect bounds) {
    text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length || text.length > 300 || !isfinite(size) || !isfinite(NSMinX(bounds)) ||
        !isfinite(NSMinY(bounds)) || !isfinite(NSWidth(bounds)) || !isfinite(NSHeight(bounds)) ||
        NSIsEmptyRect(bounds)) return nil;
    return @{@"text":text, @"size":@(size), @"x":@(NSMinX(bounds)), @"y":@(1 - NSMaxY(bounds)),
             @"w":@(NSWidth(bounds)), @"h":@(NSHeight(bounds))};
}

static NSArray<NSDictionary *> *embeddedTitleLines(PDFPage *page) {
    NSRect pageBounds = [page boundsForBox:kPDFDisplayBoxCropBox];
    NSUInteger limit = MIN(page.numberOfCharacters, 10000);
    if (!limit || NSIsEmptyRect(pageBounds)) return @[];
    PDFSelection *top = [page selectionForRange:NSMakeRange(0, limit)];
    NSMutableArray<NSDictionary *> *lines = [NSMutableArray array];
    for (PDFSelection *selection in top.selectionsByLine) {
        NSRect bounds = [selection boundsForPage:page];
        NSRect relative = NSMakeRect((NSMinX(bounds) - NSMinX(pageBounds)) / NSWidth(pageBounds),
                                     (NSMinY(bounds) - NSMinY(pageBounds)) / NSHeight(pageBounds),
                                     NSWidth(bounds) / NSWidth(pageBounds), NSHeight(bounds) / NSHeight(pageBounds));
        if (NSMaxY(relative) > 1.04 || NSMaxY(relative) < 0.12) continue;
        NSAttributedString *attributed = selection.attributedString;
        __block CGFloat total = 0;
        __block NSUInteger length = 0;
        [attributed enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, attributed.length) options:0
                            usingBlock:^(id value, NSRange range, BOOL *stop) {
            if ([value isKindOfClass:NSFont.class]) {
                CGFloat points = [value pointSize];
                if (isfinite(points) && points > 0 && points < 160) {
                    length += range.length;
                    total += points * range.length;
                }
            }
        }];
        CGFloat size = length ? total / length : NSHeight(bounds) * 0.84;
        NSDictionary *line = titleLine(selection.string, size, relative);
        if (line) [lines addObject:line];
        if (lines.count == 120) break;
    }
    return lines;
}

static NSString *recognize(PDFPage *page, NSMutableArray<NSDictionary *> *titleLines) {
    NSRect bounds = [page boundsForBox:kPDFDisplayBoxMediaBox];
    if (MIN(bounds.size.width, bounds.size.height) <= 0) return @"";
    CGFloat scale = 2200.0 / MAX(bounds.size.width, bounds.size.height);
    if (!isfinite(scale)) return @"";
    NSSize size = NSMakeSize(bounds.size.width * scale, bounds.size.height * scale);
    NSImage *thumbnail = [page thumbnailOfSize:size forBox:kPDFDisplayBoxMediaBox];
    NSRect rectangle = NSMakeRect(0, 0, thumbnail.size.width, thumbnail.size.height);
    CGImageRef image = [thumbnail CGImageForProposedRect:&rectangle context:nil hints:nil];
    if (!image) return @"";
    VNRecognizeTextRequest *request = [VNRecognizeTextRequest new];
    request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    if (@available(macOS 13.0, *)) request.automaticallyDetectsLanguage = YES;
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
    if (![handler performRequests:@[request] error:nil]) return @"";
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (VNRecognizedTextObservation *result in request.results) {
        NSString *line = [result topCandidates:1].firstObject.string;
        if (line.length) [lines addObject:line];
        if (titleLines && titleLines.count < 120) {
            CGRect rect = result.boundingBox;
            NSDictionary *layout = titleLine(line, CGRectGetHeight(rect) * NSHeight(bounds), rect);
            if (layout) [titleLines addObject:layout];
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

static NSString *metadata(PDFDocument *document, PDFDocumentAttribute key) {
    id value = document.documentAttributes[key];
    return [value isKindOfClass:NSString.class] ? value : @"";
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        BOOL titleOnly = argc == 3 && !strcmp(argv[1], "--title-only");
        BOOL layoutOnly = argc == 3 && !strcmp(argv[1], "--layout-only");
        if (argc != 2 && !titleOnly && !layoutOnly) fail(@"缺少 PDF 文件路径。");
        NSString *file = [NSString stringWithUTF8String:argv[titleOnly || layoutOnly ? 2 : 1]];
        PDFDocument *document = [[PDFDocument alloc] initWithURL:[NSURL fileURLWithPath:file]];
        if (!document) fail(@"无法读取 PDF，请检查文件是否损坏。");
        if ([document isLocked]) fail(@"PDF 受密码保护，请先解锁后重新上传。");
        if (document.pageCount < 1 || document.pageCount > 500) fail(@"PDF 必须包含 1 至 500 页。");
        document = PDDocumentWithReadableLigatures(document, [NSURL fileURLWithPath:file]);
        NSMutableArray<NSString *> *pages = [NSMutableArray array];
        NSMutableArray<NSNumber *> *blankPages = [NSMutableArray array];
        NSMutableArray<NSArray<NSDictionary *> *> *layoutRegions = [NSMutableArray array];
        NSMutableArray<NSArray<NSDictionary *> *> *layoutTables = [NSMutableArray array];
        NSUInteger ocrPages = 0;
        NSUInteger total = 0;
        NSArray *titleLines = @[];
        NSUInteger pageLimit = titleOnly ? 1 : document.pageCount;
        NSString *titleHint = metadata(document, PDFDocumentTitleAttribute);
        for (NSUInteger index = 0; index < pageLimit; index++) {
            @autoreleasepool {
                PDFPage *page = [document pageAtIndex:index];
                NSString *text = [page.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
                if (index == 0 && page) titleLines = embeddedTitleLines(page);
                if (!layoutOnly && page && text.length < 32) {
                    NSMutableArray *recognizedLayout = index == 0 ? [NSMutableArray array] : nil;
                    NSString *recognized = recognize(page, recognizedLayout);
                    if (recognized.length > text.length) {
                        text = recognized;
                        if (index == 0) titleLines = recognizedLayout;
                        ocrPages++;
                    }
                }
                total += text.length;
                if (total > 1200000) fail(@"提取的正文超过 120 万字，请将 PDF 拆分后上传。");
                if (!text.length) [blankPages addObject:@(index + 1)];
                [pages addObject:text];
                [layoutRegions addObject:page && !titleOnly ? PDLayoutRegions(page, index == 0, titleHint) : @[]];
                [layoutTables addObject:page && !titleOnly ? PDLayoutTables(page) : @[]];
            }
        }
        PDRemoveRepeatedLayoutMargins(layoutRegions);
        NSDictionary *result = @{@"title": titleHint,
                                 @"author": metadata(document, PDFDocumentAuthorAttribute),
                                 @"pages": pages, @"ocrPages": @(ocrPages), @"blankPages": blankPages,
                                 @"titleLines": titleLines, @"layout_regions": layoutRegions, @"layout_tables": layoutTables};
        NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
        if (!json) fail(@"无法保存提取的正文。");
        fwrite(json.bytes, 1, json.length, stdout);
    }
    return 0;
}

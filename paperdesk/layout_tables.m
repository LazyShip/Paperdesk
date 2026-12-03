#import "layout_tables.h"
#import <AppKit/AppKit.h>

@interface PDTableLine : NSObject
@property (nonatomic, strong) PDFSelection *selection;
@property (nonatomic, copy) NSString *text;
@property NSRect rect;
@end
@implementation PDTableLine
@end

@interface PDTableCell : NSObject
@property (nonatomic, strong) PDFSelection *selection;
@property (nonatomic, copy) NSString *text;
@property NSRect rect;
@property CGFloat points;
@property BOOL bold;
@property BOOL italic;
@property NSUInteger column;
@property NSUInteger span;
@end
@implementation PDTableCell
@end

@interface PDTableRow : NSObject
@property (nonatomic, strong) NSMutableArray<PDTableCell *> *cells;
@property CGFloat baseline;
@property (nonatomic, copy) NSString *kind;
@end
@implementation PDTableRow
@end

static NSDictionary<NSString *, NSRegularExpression *> *TablePatterns(void) {
    static NSDictionary *patterns;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *expressions = @{
            @"caption": @"^(?:table\\s+[a-z]?[0-9]+[a-z]?|表\\s*[0-9一二三四五六七八九十]+)(?:\\s*[:.。．：、–—-]\\s*|\\s*$)",
            @"note": @"^(?:notes?(?:\\(s\\))?|sources?(?:\\(s\\))?|附注|备注|来源|注)\\s*[:：]",
            @"figure": @"^(?:figure|fig\\.?)\\s+[a-z]?[0-9]+[a-z]?\\s*[.:]\\s+\\p{L}",
            @"panel": @"^(?:panel\\s+[A-Z0-9]|面板\\s*[A-Z0-9一二三四五六七八九十])\\s*[:：.]\\s*\\p{L}",
            @"source": @"^(?:sources?(?:\\(s\\))?|来源)\\s*[:：]",
            @"space": @"[\\s\\p{Z}]+",
            @"cellBreak": @"[\\s\\p{Z}]+|(?=[\\x{FFFD}\\p{Co}]\\d)",
            @"damaged": @"[\\x{FFFD}\\p{Co}]|\\(?cid:\\s*[0-9]+\\)?",
            @"damagedSign": @"^[\\s\\p{Z}]*[\\x{FFFD}\\p{Co}](?=\\d)",
            @"letters": @"\\p{L}",
            @"number": @"^(?:[np]\\s*[=:<>≤≥]\\s*)?[+−–-]?(?:\\d+(?:[.,]\\d+)*|\\.\\d+)(?:e[+−–-]?\\d+)?\\s*%?\\**$|^(?:n/?a|n\\.a\\.|n\\.s\\.)$",
        };
        NSMutableDictionary *compiled = [NSMutableDictionary dictionary];
        for (NSString *key in expressions) compiled[key] = [NSRegularExpression regularExpressionWithPattern:expressions[key]
             options:NSRegularExpressionCaseInsensitive error:NULL];
        patterns = [compiled copy];
    });
    return patterns;
}

static BOOL Match(NSString *key, NSString *text) {
    return [TablePatterns()[key] firstMatchInString:text options:0 range:NSMakeRange(0, text.length)] != nil;
}

static NSString *Clean(NSString *text) {
    if (!text.length) return @"";
    NSString *result = [TablePatterns()[@"space"] stringByReplacingMatchesInString:text options:0
         range:NSMakeRange(0, text.length) withTemplate:@" "];
    return [result stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

static CGAffineTransform ReadingTransform(NSInteger angle) {
    if (angle == -90) return CGAffineTransformMake(0, -1, 1, 0, 0, 0);
    if (angle == 90) return CGAffineTransformMake(0, 1, -1, 0, 0, 0);
    return CGAffineTransformIdentity;
}

static NSArray<NSNumber *> *Normalized(NSRect rect, NSRect crop) {
    rect = NSIntersectionRect(rect, crop);
    return @[@((NSMinX(rect) - NSMinX(crop)) / NSWidth(crop)), @((NSMaxY(crop) - NSMaxY(rect)) / NSHeight(crop)),
             @(NSWidth(rect) / NSWidth(crop)), @(NSHeight(rect) / NSHeight(crop))];
}

static void AddNativeLine(NSMutableArray<PDTableLine *> *lines, PDFSelection *selection, PDFPage *page, NSRect crop) {
    NSString *source = Clean(selection.string);
    NSRect bounds = [selection boundsForPage:page];
    if (!source.length || source.length > 450 || NSIsEmptyRect(bounds) || !NSContainsRect(NSInsetRect(crop, -3, -3), bounds)) return;
    PDTableLine *line = [PDTableLine new];
    line.selection = selection;
    line.text = source;
    line.rect = bounds;
    [lines addObject:line];
}

static NSArray<PDTableLine *> *NativeLines(PDFPage *page, NSRect crop) {
    NSMutableArray<PDTableLine *> *lines = [NSMutableArray array];
    PDFSelection *pageSelection = [page selectionForRange:NSMakeRange(0, MIN(page.numberOfCharacters, 22000))];
    for (PDFSelection *line in pageSelection.selectionsByLine) {
        NSUInteger ranges = [line numberOfTextRangesOnPage:page];
        if (ranges == 1) AddNativeLine(lines, line, page, crop);
        else for (NSUInteger index = 0; index < MIN(24, ranges); index++) {
            NSRange range = [line rangeAtIndex:index onPage:page];
            if (range.location != NSNotFound && range.length) AddNativeLine(lines, [page selectionForRange:range], page, crop);
        }
        if (lines.count > 300) break;
    }
    return lines;
}

static NSInteger CaptionRotation(PDTableLine *line, PDFPage *page) {
    if (NSWidth(line.rect) > NSHeight(line.rect)) return 0;
    NSRange range = [line.selection rangeAtIndex:0 onPage:page];
    if (range.location == NSNotFound || range.length < 4) return 0;
    PDFSelection *start = [page selectionForRange:NSMakeRange(range.location, 1)];
    PDFSelection *end = [page selectionForRange:NSMakeRange(NSMaxRange(range) - 2, 1)];
    return NSMidY([end boundsForPage:page]) > NSMidY([start boundsForPage:page]) ? -90 : 90;
}

static NSArray<NSValue *> *ReadingRules(NSArray<NSValue *> *physical, CGAffineTransform transform) {
    NSMutableArray<NSValue *> *lines = [NSMutableArray array];
    for (NSValue *value in physical) {
        NSRect rect = CGRectApplyAffineTransform(value.rectValue, transform);
        if (NSWidth(rect) > NSHeight(rect) * 9 && NSWidth(rect) >= 12) [lines addObject:[NSValue valueWithRect:rect]];
    }
    [lines sortUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
        return [@(NSMinX(a.rectValue)) compare:@(NSMinX(b.rectValue))];
    }];
    NSMutableArray<NSValue *> *merged = [NSMutableArray array];
    for (NSValue *value in lines) {
        NSRect rect = value.rectValue;
        NSUInteger found = [merged indexOfObjectPassingTest:^BOOL(NSValue *previous, NSUInteger index, BOOL *stop) {
            NSRect rule = previous.rectValue;
            return fabs(NSMidY(rule) - NSMidY(rect)) <= 1 && NSMaxX(rule) + 2.4 >= NSMinX(rect);
        }];
        if (found == NSNotFound) [merged addObject:value];
        else {
            NSRect rule = merged[found].rectValue;
            CGFloat left = MIN(NSMinX(rule), NSMinX(rect)), right = MAX(NSMaxX(rule), NSMaxX(rect));
            CGFloat low = MIN(NSMinY(rule), NSMinY(rect)), high = MAX(NSMaxY(rule), NSMaxY(rect));
            merged[found] = [NSValue valueWithRect:NSMakeRect(left, low, right - left, high - low)];
        }
    }
    [merged sortUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
        return [@(NSMidY(b.rectValue)) compare:@(NSMidY(a.rectValue))];
    }];
    return merged;
}

static PDTableCell *MakeCell(PDFSelection *selection, PDFPage *page, CGAffineTransform transform) {
    NSString *text = Clean(selection.string);
    NSRect box = CGRectApplyAffineTransform([selection boundsForPage:page], transform);
    if (!text.length || text.length > 350 || NSIsEmptyRect(box) || NSHeight(box) < 3 || NSHeight(box) > 30) return nil;
    NSAttributedString *attributes = selection.attributedString;
    __block CGFloat total = 0;
    __block NSUInteger weight = 0, bold = 0, italic = 0;
    [attributes enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, attributes.length) options:0
          usingBlock:^(id object, NSRange range, BOOL *stop) {
        if (![object isKindOfClass:NSFont.class]) return;
        NSFont *font = object;
        if (!(font.pointSize >= 3 && font.pointSize <= 30)) return;
        NSString *name = font.fontName.lowercaseString;
        NSFontDescriptorSymbolicTraits traits = font.fontDescriptor.symbolicTraits;
        total += font.pointSize * range.length;
        weight += range.length;
        if ((traits & NSFontDescriptorTraitBold) || [name containsString:@"bold"]) bold += range.length;
        if ((traits & NSFontDescriptorTraitItalic) || [name containsString:@"italic"] || [name containsString:@"oblique"]) italic += range.length;
    }];
    PDTableCell *cell = [PDTableCell new];
    cell.text = text;
    cell.selection = selection;
    cell.points = weight ? total / weight : NSHeight(box) * 0.85;
    cell.bold = weight && bold * 2 >= weight;
    cell.italic = weight && italic * 2 >= weight;
    cell.span = 1;
    NSString *source = selection.string;
    NSTextCheckingResult *sign = [TablePatterns()[@"damagedSign"] firstMatchInString:source options:0 range:NSMakeRange(0, source.length)];
    if (sign && [selection numberOfTextRangesOnPage:page] == 1) {
        NSRange native = [selection rangeAtIndex:0 onPage:page];
        NSUInteger firstDigit = NSMaxRange(sign.range);
        if (native.location != NSNotFound && firstDigit < native.length) {
            PDFSelection *digit = [page selectionForRange:NSMakeRange(native.location + firstDigit, 1)];
            NSRect digitBox = CGRectApplyAffineTransform([digit boundsForPage:page], transform);
            // Keep a sign-width margin around the number even when its missing glyph's bounds fill a column gap.
            CGFloat start = NSMinX(digitBox) - cell.points * .85;
            if (!NSIsEmptyRect(digitBox) && start > NSMinX(box) && start < NSMaxX(box)) {
                box.size.width = NSMaxX(box) - start;
                box.origin.x = start;
            }
        }
    }
    cell.rect = box;
    return cell;
}

static NSArray<PDTableCell *> *SplitCells(PDTableLine *line, PDFPage *page, CGAffineTransform transform) {
    NSString *source = line.selection.string;
    NSRange native = [line.selection rangeAtIndex:0 onPage:page];
    PDTableCell *whole = MakeCell(line.selection, page, transform);
    if (!whole) return @[];
    if (native.location == NSNotFound || source.length > native.length || native.length - source.length > 1) return @[whole];
    NSMutableArray<NSValue *> *ranges = [NSMutableArray array];
    NSMutableDictionary<NSNumber *, NSNumber *> *tightEnds = [NSMutableDictionary dictionary];
    NSUInteger start = 0;
    for (NSTextCheckingResult *match in [TablePatterns()[@"cellBreak"] matchesInString:source options:0 range:NSMakeRange(0, source.length)]) {
        NSRange space = match.range;
        if (space.location == start) { start = NSMaxRange(space); continue; }
        if (NSMaxRange(space) >= source.length) break;
        CGFloat gap = 0;
        CGFloat glyphEnd = 0;
        if (space.length) {
            PDFSelection *selection = [page selectionForRange:NSMakeRange(native.location + space.location, space.length)];
            gap = NSWidth(CGRectApplyAffineTransform([selection boundsForPage:page], transform));
        } else {
            // A missing glyph can hide the space before a coefficient in PDFKit's text.
            NSRange previous = [source rangeOfComposedCharacterSequenceAtIndex:space.location - 1];
            PDFSelection *left = [page selectionForRange:NSMakeRange(native.location + previous.location, previous.length)];
            PDFSelection *right = [page selectionForRange:NSMakeRange(native.location + space.location, 1)];
            NSRect leftBox = CGRectApplyAffineTransform([left boundsForPage:page], transform);
            NSRect rightBox = CGRectApplyAffineTransform([right boundsForPage:page], transform);
            NSAttributedString *attributes = left.attributedString;
            NSFont *font = attributes.length ? [attributes attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL] : nil;
            if (!NSIsEmptyRect(leftBox) && !NSIsEmptyRect(rightBox) && [font isKindOfClass:NSFont.class]) {
                CGFloat advance = [left.string sizeWithAttributes:@{NSFontAttributeName:font}].width;
                if (advance > 0 && advance <= whole.points * 1.25) {
                    // Selection bounds can absorb the missing inter-cell space in the previous character.
                    glyphEnd = MIN(NSMaxX(leftBox), NSMinX(leftBox) + advance + .65);
                    gap = NSMinX(rightBox) - glyphEnd;
                }
            }
        }
        if (gap >= (space.length ? MAX(4.8, whole.points * .77) : MAX(2.1, whole.points * .3))) {
            [ranges addObject:[NSValue valueWithRange:NSMakeRange(start, space.location - start)]];
            if (!space.length) tightEnds[@(space.location)] = @(glyphEnd);
            start = NSMaxRange(space);
        }
    }
    if (!ranges.count) return @[whole];
    if (start < source.length) [ranges addObject:[NSValue valueWithRange:NSMakeRange(start, source.length - start)]];
    NSMutableArray<PDTableCell *> *cells = [NSMutableArray array];
    for (NSValue *value in ranges) {
        NSRange range = value.rangeValue;
        PDFSelection *selection = [page selectionForRange:NSMakeRange(native.location + range.location, range.length)];
        PDTableCell *cell = MakeCell(selection, page, transform);
        if (!cell || ![cell.text isEqualToString:Clean([source substringWithRange:range])]) return @[whole];
        NSNumber *end = tightEnds[@(NSMaxRange(range))];
        CGFloat tightEnd = end.doubleValue;
        if (end && tightEnd > NSMinX(cell.rect) && tightEnd < NSMaxX(cell.rect)) {
            NSRect rect = cell.rect;
            rect.size.width = tightEnd - NSMinX(rect);
            cell.rect = rect;
        }
        [cells addObject:cell];
    }
    return cells;
}

static void AppendLine(PDTableRow *row, PDTableLine *line, PDFPage *page, CGAffineTransform transform, BOOL split) {
    if (split) [row.cells addObjectsFromArray:SplitCells(line, page, transform)];
    else {
        PDTableCell *cell = MakeCell(line.selection, page, transform);
        if (cell) [row.cells addObject:cell];
    }
}

static BOOL InsideTable(PDTableLine *line, NSRect frame, CGAffineTransform transform) {
    NSRect box = CGRectApplyAffineTransform(line.rect, transform);
    return NSContainsRect(NSInsetRect(frame, -3, -1.7), box) && NSHeight(box) <= 22 && !Match(@"caption", line.text);
}

static NSArray<PDTableRow *> *ReadRows(NSArray<PDTableLine *> *lines, PDFPage *page, PDTableLine *caption,
                                      NSRect frame, CGFloat header, CGAffineTransform transform) {
    NSArray<PDTableLine *> *ordered = [lines sortedArrayUsingComparator:^NSComparisonResult(PDTableLine *a, PDTableLine *b) {
        NSRect first = CGRectApplyAffineTransform(a.rect, transform), second = CGRectApplyAffineTransform(b.rect, transform);
        if (fabs(NSMidY(first) - NSMidY(second)) <= 1.5) return [@(NSMinX(first)) compare:@(NSMinX(second))];
        return [@(NSMidY(second)) compare:@(NSMidY(first))];
    }];
    NSMutableArray<PDTableRow *> *rows = [NSMutableArray array];
    BOOL notes = NO;
    for (PDTableLine *line in ordered) {
        NSRect box = CGRectApplyAffineTransform(line.rect, transform);
        BOOL isCaption = line == caption;
        if (!isCaption && !InsideTable(line, frame, transform)) continue;
        notes = notes || (!isCaption && Match(@"note", line.text));
        CGFloat y = NSMidY(box);
        PDTableRow *row = rows.lastObject;
        if (!row || fabs(y - row.baseline) > 1.65) {
            row = [PDTableRow new];
            row.baseline = y;
            row.kind = isCaption ? @"caption" : notes ? @"note" : y > header ? @"header" : @"body";
            row.cells = [NSMutableArray array];
            [rows addObject:row];
        }
        AppendLine(row, line, page, transform, !isCaption && !notes);
    }
    return rows;
}

static NSArray<NSString *> *SourceLines(PDFPage *page, NSArray<PDTableLine *> *lines, PDTableLine *caption,
                                      NSRect frame, CGAffineTransform transform) {
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithObject:caption.text];
    for (PDTableLine *line in lines) if (InsideTable(line, frame, transform)) [parts addObject:line.text];
    // PDFKit may combine adjacent selections into a raw line, or emit header fragments in a different reading order.
    // Match against the page text so ordinary translation can remove exact lines without guessing from the painted row order.
    NSMutableArray<NSString *> *source = [NSMutableArray array];
    NSUInteger next = 0;
    for (NSString *fragment in [page.string componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *raw = Clean(fragment);
        if (!raw.length) continue;
        NSUInteger limit = MIN(parts.count, next + (source.count ? 12 : 1));
        for (NSUInteger start = next; start < limit; start++) {
            if (![raw hasPrefix:parts[start]]) continue;
            NSMutableString *joined = [parts[start] mutableCopy];
            NSUInteger end = start + 1;
            while (end < parts.count && joined.length < raw.length && [raw hasPrefix:joined]) {
                [joined appendString:@" "];
                [joined appendString:parts[end++]];
            }
            if (![raw isEqualToString:joined]) continue;
            [source addObject:raw];
            next = end;
            break;
        }
        if (next == parts.count) break;
    }
    return source;
}

static BOOL SpansTable(PDTableRow *row) {
    return [row.kind isEqualToString:@"caption"] || [row.kind isEqualToString:@"note"] || [row.kind isEqualToString:@"panel"];
}

// Some embedded TeX fonts map unrelated operators to the same replacement character.
// Retain the rendered operators and numbers. Only replace independently selectable words.
static NSArray<NSDictionary *> *TableWordsBesideSymbols(PDTableCell *cell, NSDictionary *metadata, NSRect display) {
    PDFSelection *selection = cell.selection;
    PDFPage *page = selection.pages.firstObject;
    NSString *source = selection.string;
    if (!page || [metadata[@"rotation"] integerValue] || !source.length ||
        !Match(@"damaged", source) || [selection numberOfTextRangesOnPage:page] != 1) return nil;
    CGPDFDictionaryRef resources, fonts;
    if (!CGPDFDictionaryGetDictionary(CGPDFPageGetDictionary(page.pageRef), "Resources", &resources) ||
        !CGPDFDictionaryGetDictionary(resources, "Font", &fonts)) return nil;
    __block BOOL mathFont = NO;
    CGPDFDictionaryApplyBlock(fonts, ^bool(const char *key, CGPDFObjectRef obj, void *ignored) {
        CGPDFDictionaryRef font;
        const char *name = NULL;
        if (CGPDFObjectGetValue(obj, kCGPDFObjectTypeDictionary, &font) &&
            CGPDFDictionaryGetName(font, "BaseFont", &name) && !strcmp(name,"TeX_CM_Maths_Symbols")) mathFont = YES;
        return !mathFont;
    }, NULL);
    if (!mathFont) return nil;
    static NSRegularExpression *phrases;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        phrases = [NSRegularExpression regularExpressionWithPattern:@"[A-Za-z][a-z]{1,}(?:[, ]+[A-Za-z][a-z]{1,})*[.,]?"
                        options:0 error:NULL];
    });
    NSRange native = [selection rangeAtIndex:0 onPage:page];
    if (native.location == NSNotFound || source.length > native.length) return nil;
    NSArray *found = [phrases matchesInString:source options:0 range:NSMakeRange(0, source.length)];
    if (!found.count) return nil;
    NSUInteger wordCount = 0;
    NSMutableArray *pieces = [NSMutableArray array];
    CGFloat precedingRight = -CGFLOAT_MAX;
    NSUInteger start = 0;
    for (NSUInteger i = 0; i <= found.count; i++) {
        NSRange words = i < found.count ? [found[i] range] : NSMakeRange(source.length, 0);
        for (NSValue *piece in @[[NSValue valueWithRange:NSMakeRange(start, words.location-start)], [NSValue valueWithRange:words]]) {
            NSRange span = piece.rangeValue;
            while (span.length && [NSCharacterSet.whitespaceCharacterSet characterIsMember:[source characterAtIndex:span.location]]) { span.location++; span.length--; }
            while (span.length && [NSCharacterSet.whitespaceCharacterSet characterIsMember:[source characterAtIndex:NSMaxRange(span)-1]]) span.length--;
            if (!span.length) continue;
            NSString *literal = [source substringWithRange:span];
            PDFSelection *part = [page selectionForRange:NSMakeRange(native.location+span.location,span.length)];
            NSRect rect = [part boundsForPage:page];
            if (![part.string isEqual:literal] || NSIsEmptyRect(rect) || NSMinX(rect) < precedingRight-.05 ||
                !NSContainsRect(NSInsetRect(cell.rect,-1,-1),rect)) return nil;
            precedingRight = NSMaxX(rect);
            BOOL translate = span.location >= words.location && i < found.count;
            if (translate) wordCount += [[literal componentsSeparatedByString:@" "] count];
            NSMutableDictionary *fragment = [metadata mutableCopy];
            fragment[@"text"] = literal;
            fragment[@"rect"] = fragment[@"box"] = Normalized(rect, display);
            fragment[@"translate"] = @(translate);
            fragment[@"align"] = @"left";
            [pieces addObject:fragment];
        }
        start = NSMaxRange(words);
    }
    return wordCount >= 2 ? pieces : nil;
}

static NSArray<NSDictionary *> *GridCells(NSArray<PDTableRow *> *rows, NSArray<NSValue *> *dividers,
                                          NSRect frame, NSRect display, CGAffineTransform toDisplay, NSInteger rotation) {
    NSArray<PDTableCell *> *template = @[];
    NSUInteger dense = 0, dataRows = 0;
    for (PDTableRow *row in rows) {
        if (SpansTable(row)) continue;
        dataRows++;
        if (row.cells.count >= 2) dense++;
        if (row.cells.count > template.count) template = row.cells;
    }
    if (dense < 2 || dense * 2 < dataRows || template.count > 30) return @[];
    NSUInteger columns = template.count;
    CGFloat edges[31], start[30], end[30];
    edges[0] = NSMinX(frame);
    edges[columns] = NSMaxX(frame);
    for (NSUInteger index = 0; index < columns; index++) {
        start[index] = CGFLOAT_MAX;
        end[index] = -CGFLOAT_MAX;
        if (!index) continue;
        CGFloat left = NSMaxX(template[index - 1].rect), right = NSMinX(template[index].rect);
        // Header labels are often shorter than data. Use the gap across all complete rows.
        for (PDTableRow *row in rows) {
            if (SpansTable(row)) continue;
            if (row.cells.count == columns) {
                left = MAX(left, NSMaxX(row.cells[index - 1].rect));
                right = MIN(right, NSMinX(row.cells[index].rect));
                continue;
            }
            // Sparse rows can have wide labels aligned with an identifiable column.
            for (PDTableCell *cell in row.cells) {
                NSRect rect = cell.rect;
                CGFloat tolerance = MAX(2, cell.points * .43);
                if (fabs(NSMinX(rect) - NSMinX(template[index - 1].rect)) < tolerance && NSMaxX(rect) < right - 2) {
                    left = MAX(left, NSMaxX(rect));
                }
                if (fabs(NSMinX(rect) - NSMinX(template[index].rect)) < tolerance && NSMinX(rect) > left + 2) {
                    right = MIN(right, NSMinX(rect));
                }
            }
        }
        if (right < left + 2) return @[];
        edges[index] = (left + right) / 2;
        for (NSValue *value in dividers) {
            NSRect rule = value.rectValue;
            CGFloat x = NSMidX(rule);
            if (x > left && x < right && NSHeight(NSIntersectionRect(NSInsetRect(rule, -.15, 0), frame)) > NSHeight(frame) * .35) {
                edges[index] = x;
                break;
            }
        }
    }
    for (PDTableRow *row in rows) {
        if (SpansTable(row)) continue;
        NSMutableIndexSet *occupied = [NSMutableIndexSet indexSet];
        for (PDTableCell *cell in row.cells) {
            NSUInteger column = 0, last = 0;
            while (column + 1 < columns && NSMinX(cell.rect) >= edges[column + 1] - 1) column++;
            last = column;
            while (last + 1 < columns && NSMaxX(cell.rect) > edges[last + 1] + 1) last++;
            NSRange coverage = NSMakeRange(column, last - column + 1);
            if ([occupied intersectsIndexesInRange:coverage]) return @[];
            [occupied addIndexesInRange:coverage];
            cell.column = column;
            cell.span = coverage.length;
            if (coverage.length == 1) {
                start[column] = MIN(start[column], NSMinX(cell.rect));
                end[column] = MAX(end[column], NSMaxX(cell.rect));
            }
        }
    }
    NSMutableArray<NSDictionary *> *cells = [NSMutableArray array];
    for (NSUInteger rowIndex = 0; rowIndex < rows.count; rowIndex++) {
        PDTableRow *row = rows[rowIndex];
        BOOL full = SpansTable(row);
        for (NSUInteger cellIndex = 0; cellIndex < row.cells.count; cellIndex++) {
            PDTableCell *cell = row.cells[cellIndex];
            NSUInteger stop = cell.column + cell.span;
            NSRect rect = cell.rect;
            CGFloat safeRight = full ? NSMaxX(frame) : edges[stop] - 2;
            if (!full && stop < columns && start[stop] < CGFLOAT_MAX) safeRight = MIN(safeRight, start[stop] - 2);
            if (cellIndex + 1 < row.cells.count) safeRight = MIN(safeRight, NSMinX(row.cells[cellIndex + 1].rect) - .6);
            CGFloat left = NSMinX(rect), right = MAX(NSMaxX(rect), safeRight);
            NSString *align = @"left";
            if (!full && cell.span == 1 && NSMinX(rect) - start[cell.column] >= 3 && fabs(NSMaxX(rect) - end[cell.column]) <= 1.2) {
                CGFloat boundary = edges[cell.column] + 2;
                if (cell.column > 0 && end[cell.column - 1] > -CGFLOAT_MAX) boundary = MAX(boundary, end[cell.column - 1] + 2);
                left = MIN(left, boundary);
                right = NSMaxX(rect);
                align = @"right";
            }
            NSRect fit = NSMakeRect(left, NSMinY(rect), right - left, NSHeight(rect));
            BOOL translate = Match(@"letters", cell.text) && !Match(@"number", cell.text) && !Match(@"damaged", cell.text);
            NSDictionary *metadata = @{@"text":cell.text, @"rect":Normalized(CGRectApplyAffineTransform(rect, toDisplay), display),
                @"box":Normalized(CGRectApplyAffineTransform(fit, toDisplay), display), @"row":@(rowIndex), @"column":@(full ? 0 : cell.column),
                @"row_span":@1, @"column_span":@(full ? columns : cell.span), @"align":align, @"rotation":@(rotation), @"kind":row.kind,
                @"font_pt":@(cell.points), @"bold":@(cell.bold), @"italic":@(cell.italic), @"translate":@(translate)};
            NSArray *fragments = !translate ? TableWordsBesideSymbols(cell,metadata,display) : nil;
            if (fragments.count) [cells addObjectsFromArray:fragments];
            else [cells addObject:metadata];
        }
    }
    return cells;
}

static NSArray<NSDictionary *> *BuildCells(NSArray<PDTableRow *> *rows, NSArray<NSValue *> *dividers,
                                          NSRect frame, NSRect display, CGAffineTransform toDisplay, NSInteger rotation) {
    NSArray *ordinary = GridCells(rows, dividers, frame, display, toDisplay, rotation);
    if (ordinary.count) return ordinary;
    // Panels of one table can use different numbers of columns. Measure each panel against its own rows.
    NSMutableIndexSet *panels = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < rows.count; i++) {
        PDTableRow *row = rows[i];
        if (row.cells.count == 1 && Match(@"panel", row.cells.firstObject.text)) [panels addIndex:i];
    }
    if (panels.count < 2) return @[];
    NSMutableArray *result = [NSMutableArray array];
    NSUInteger offset = 0;
    for (NSUInteger panel = panels.firstIndex; panel != NSNotFound; panel = [panels indexGreaterThanIndex:panel]) {
        NSUInteger next = [panels indexGreaterThanIndex:panel];
        NSUInteger end = next == NSNotFound ? rows.count : next;
        PDTableRow *label = rows[panel];
        NSString *saved = label.kind;
        label.kind = @"panel";
        NSArray *cells = GridCells([rows subarrayWithRange:NSMakeRange(offset, end - offset)], dividers, frame, display, toDisplay, rotation);
        label.kind = saved;
        if (!cells.count) return @[];
        for (NSDictionary *cell in cells) {
            NSMutableDictionary *entry = [cell mutableCopy];
            entry[@"row"] = @(offset + [cell[@"row"] unsignedIntegerValue]);
            [result addObject:entry];
        }
        offset = end;
    }
    return result;
}

static NSUInteger ClosingRule(NSArray<NSValue *> *borders, NSArray<PDTableLine *> *lines,
                              NSRect top, CGFloat nextCaption, CGAffineTransform transform) {
    NSUInteger closing = NSNotFound;
    for (PDTableLine *line in lines) {
        if (!Match(@"source", line.text)) continue;
        NSRect box = CGRectApplyAffineTransform(line.rect, transform);
        if (NSMaxY(box) >= NSMidY(top) || NSMinY(box) <= nextCaption || NSHeight(box) > 22 ||
            fabs(NSMinX(box) - NSMinX(top)) > 13 || NSMaxX(box) > NSMaxX(top) + 3) continue;
        for (NSUInteger index = 0; index < borders.count; index++) {
            CGFloat gap = NSMinY(box) - NSMidY(borders[index].rectValue);
            if (gap < -.65) continue;
            // The first matching rule below the source belongs to the table when it is next to the note.
            if (gap <= MAX(10, NSHeight(box) * 1.65) && (closing == NSNotFound || index > closing)) closing = index;
            break;
        }
    }
    return closing;
}

static BOOL CaptionAligned(NSRect label, NSRect rule) {
    if (fabs(NSMinX(label) - NSMinX(rule)) <= 13) return YES;
    return NSMinX(label) >= NSMinX(rule) - 2 && NSMaxX(label) <= NSMaxX(rule) + 2 &&
           fabs(NSMidX(label) - NSMidX(rule)) <= MAX(4, NSWidth(rule) * .035);
}

static NSDictionary *FindTable(PDTableLine *caption, NSArray<PDTableLine *> *lines, NSArray<NSValue *> *physicalRules,
                               PDFPage *page, NSRect display, CGAffineTransform pageTransform, NSInteger pageRotation) {
    NSInteger angle = CaptionRotation(caption, page);
    NSInteger rotation = (pageRotation + angle + 360) % 360;
    if (rotation == 180) return nil;
    if (rotation == 270) rotation = -90;
    CGAffineTransform transform = ReadingTransform(angle);
    CGAffineTransform toDisplay = CGAffineTransformConcat(CGAffineTransformInvert(transform), pageTransform);
    NSRect label = CGRectApplyAffineTransform(caption.rect, transform);
    NSArray<NSValue *> *rules = ReadingRules(physicalRules, transform);
    NSMutableArray<NSValue *> *dividers = [NSMutableArray array];
    for (NSValue *value in physicalRules) {
        NSRect rect = CGRectApplyAffineTransform(value.rectValue, transform);
        if (NSHeight(rect) > NSWidth(rect) * 9) [dividers addObject:[NSValue valueWithRect:rect]];
    }
    NSRect top = NSZeroRect;
    for (NSValue *value in rules) {
        NSRect rule = value.rectValue;
        CGFloat gap = NSMinY(label) - NSMidY(rule);
        if (gap >= -.5 && gap <= 31 && NSWidth(rule) >= 48 && CaptionAligned(label, rule)) {
            top = rule;
            break;
        }
    }
    if (NSWidth(top) <= 0) return nil;
    CGFloat nextCaption = -CGFLOAT_MAX;
    for (PDTableLine *line in lines) {
        if (line == caption || !Match(@"caption", line.text)) continue;
        NSRect box = CGRectApplyAffineTransform(line.rect, transform);
        if (NSHeight(box) < 22 && NSMaxY(box) < NSMidY(top) && CaptionAligned(box, top)) nextCaption = MAX(nextCaption, NSMaxY(box));
    }
    NSMutableArray<NSValue *> *borders = [NSMutableArray array];
    CGFloat widthTolerance = MAX(5, NSWidth(top) * .075);
    for (NSValue *value in rules) {
        NSRect rule = value.rectValue;
        CGFloat height = NSMidY(top) - NSMidY(rule);
        if (height >= 12 && NSMidY(rule) > nextCaption && fabs(NSMinX(rule) - NSMinX(top)) <= widthTolerance &&
            fabs(NSMaxX(rule) - NSMaxX(top)) <= widthTolerance) [borders addObject:value];
    }
    NSUInteger closing = ClosingRule(borders, lines, top, nextCaption, transform);
    if (closing != NSNotFound && closing + 1 < borders.count) {
        [borders removeObjectsInRange:NSMakeRange(closing + 1, borders.count - closing - 1)];
    }
    for (NSValue *value in borders.reverseObjectEnumerator) {
        NSRect lower = value.rectValue;
        NSRect frame = NSMakeRect(NSMinX(top), NSMidY(lower), NSWidth(top), NSMidY(top) - NSMidY(lower));
        CGFloat fullHeight = NSMidY(top) - NSMidY(borders.lastObject.rectValue);
        if (NSHeight(frame) < fullHeight * .52) break;
        CGFloat header = borders.firstObject == value ? NSMidY(top) : NSMidY(borders.firstObject.rectValue);
        NSArray<PDTableRow *> *rows = ReadRows(lines, page, caption, frame, header, transform);
        NSArray<NSDictionary *> *cells = BuildCells(rows, dividers, frame, display, toDisplay, rotation);
        if (!cells.count || cells.count > 360) continue;
        NSArray<NSString *> *source = SourceLines(page, lines, caption, frame, transform);
        NSRect footprint = NSUnionRect(frame, label);
        NSRect physical = CGRectApplyAffineTransform(footprint, toDisplay);
        return @{@"rect":Normalized(physical, display), @"rotation":@(rotation), @"cells":cells, @"source_lines":source};
    }
    return nil;
}

// Protect the entire token containing a corrupt operator, including its numeric value.
// The surrounding prose remains a complete phrase even if it includes ordinary punctuation.
static NSArray<NSDictionary *> *NoteBesideSymbols(PDTableCell *cell, NSDictionary *held,
        NSRect display, CGAffineTransform transform) {
    PDFSelection *selection=cell.selection;
    PDFPage *page=selection.pages.firstObject;
    NSString *source=selection.string;
    if ([selection numberOfTextRangesOnPage:page]!=1) return @[held];
    NSRange native=[selection rangeAtIndex:0 onPage:page];
    if (native.location==NSNotFound || native.length<source.length) return @[held];
    static NSRegularExpression *damagedToken;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        damagedToken=[NSRegularExpression regularExpressionWithPattern:@"[^\\s]*[\\x{FFFD}\\p{Co}¼þ][^\\s]*"
            options:0 error:NULL];
    });
    NSArray *matches=[damagedToken matchesInString:source options:0 range:NSMakeRange(0,source.length)];
    if (!matches.count) return @[held];
    NSUInteger start=0;
    NSMutableArray *pieces=[NSMutableArray array];
    CGFloat right=-CGFLOAT_MAX;
    for (NSUInteger i=0;i<=matches.count;i++) {
        NSRange symbol=i<matches.count?[matches[i] range]:NSMakeRange(source.length,0);
        NSRange runs[]={NSMakeRange(start,symbol.location-start),symbol};
        for (NSUInteger k=0;k<2;k++) {
            NSRange range=runs[k];
            while (range.length && [NSCharacterSet.whitespaceAndNewlineCharacterSet characterIsMember:[source characterAtIndex:range.location]]) {range.location++;range.length--;}
            while (range.length && [NSCharacterSet.whitespaceAndNewlineCharacterSet characterIsMember:[source characterAtIndex:NSMaxRange(range)-1]]) range.length--;
            if (!range.length) continue;
            NSString *literal=[source substringWithRange:range];
            PDFSelection *part=[page selectionForRange:NSMakeRange(native.location+range.location,range.length)];
            NSRect r=[part boundsForPage:page];
            if (![part.string isEqual:literal] || NSIsEmptyRect(r) || NSMinX(r)<right-.05 ||
                !NSContainsRect(NSInsetRect(cell.rect,-1,-1),r)) return @[held];
            right=NSMaxX(r);
            NSMutableDictionary *piece=[held mutableCopy];
            piece[@"rect"]=piece[@"box"]=Normalized(CGRectApplyAffineTransform(r,transform),display);
            piece[@"text"]=Clean(literal);
            piece[@"translate"]=@(k==0 && Match(@"letters",literal));
            [pieces addObject:piece];
        }
        start=NSMaxRange(symbol);
    }
    return pieces;
}

// Many journals put multi-line notes just below the last table rule or beneath a figure.
// Anchor at an explicit note label and follow only its own tightly spaced printed lines.
static NSArray<NSDictionary *> *OutsideNotes(PDFPage *page, NSArray<PDTableLine *> *lines,
        NSArray<NSDictionary *> *tables, NSRect display, CGAffineTransform transform) {
    NSArray<PDTableLine *> *ordered = [lines sortedArrayUsingComparator:^NSComparisonResult(PDTableLine *a, PDTableLine *b) {
        if (fabs(NSMidY(a.rect) - NSMidY(b.rect)) <= 2)
            return [@(NSMinX(a.rect)) compare:@(NSMinX(b.rect))];
        return [@(NSMidY(b.rect)) compare:@(NSMidY(a.rect))];
    }];
    NSMutableArray *result = [NSMutableArray array];
    for (NSUInteger index = 0; index < ordered.count; index++) {
        PDTableLine *start = ordered[index];
        BOOL figure=Match(@"figure",start.text);
        if ((!figure && (!Match(@"note", start.text) || Match(@"source", start.text))) || CaptionRotation(start,page)) continue;
        NSArray *anchor = Normalized(CGRectApplyAffineTransform(start.rect, transform), display);
        CGFloat ax = [anchor[0] doubleValue] + .5 * [anchor[2] doubleValue];
        CGFloat ay = [anchor[1] doubleValue] + .5 * [anchor[3] doubleValue];
        BOOL inGrid = NO;
        for (NSDictionary *table in tables) {
            NSArray *r = table[@"rect"];
            if (ax >= [r[0] doubleValue] && ax <= [r[0] doubleValue]+[r[2] doubleValue] &&
                ay >= [r[1] doubleValue] && ay <= [r[1] doubleValue]+[r[3] doubleValue]) {inGrid=YES; break;}
        }
        if (inGrid) continue;
        PDTableCell *first = MakeCell(start.selection,page,CGAffineTransformIdentity);
        if (!first) continue;
        if (figure) {
            if (Match(@"damaged",start.text) || [start.text containsString:@"\uFFFC"] ||
                [start.selection numberOfTextRangesOnPage:page]!=1 || NSHeight(start.rect)>first.points*1.65) continue;
            BOOL overlaps=NO;
            for (PDTableLine *other in lines) {
                if (other==start) continue;
                NSRect intersection=NSIntersectionRect(start.rect,other.rect);
                if (NSWidth(intersection)>.1 && NSHeight(intersection)>.1) {overlaps=YES;break;}
            }
            if (overlaps) continue;
            NSDictionary *caption=@{@"text":start.text,@"rect":anchor,@"box":anchor,@"row":@0,@"column":@0,
                @"column_span":@1,@"row_span":@1,@"font_pt":@(first.points),@"bold":@(first.bold),
                @"italic":@(first.italic),@"align":@"left",@"rotation":@0,@"translate":@YES,@"kind":@"figure_caption"};
            [result addObject:@{@"rect":anchor,@"rotation":@0,@"note_only":@YES,@"cells":@[caption],@"source_lines":@[start.text]}];
            continue;
        }
        CGFloat font = first.points, left = NSMinX(start.rect), previousY = NSMidY(start.rect);
        NSMutableArray *pieces = [NSMutableArray array], *source = [NSMutableArray array];
        NSMutableString *plain = [NSMutableString string];
        __block NSRect block = NSZeroRect;
        NSRect footprint = NSZeroRect;
        void (^flush)(void) = ^{
            if (!plain.length) return;
            NSArray *r = Normalized(CGRectApplyAffineTransform(block,transform),display);
            [pieces addObject:@{@"text":plain.copy, @"rect":r, @"box":r, @"font_pt":@(font),
                @"row":@(pieces.count), @"column":@0, @"column_span":@1, @"row_span":@1,
                @"kind":@"note", @"align":@"left", @"rotation":@0, @"translate":@YES}];
            [plain setString:@""];
            block = NSZeroRect;
        };
        for (NSUInteger j=index; j<MIN(index+30,ordered.count); j++) {
            PDTableLine *line=ordered[j];
            NSRect r=line.rect;
            CGFloat step=previousY-NSMidY(r);
            BOOL sameRow=fabs(step)<.35*font;
            BOOL centeredTail = j>index+1 && NSMinX(r)>left && NSMaxX(r)<NSMaxX(footprint) &&
                fabs(NSMidX(r)-NSMidX(footprint))<MAX(4,NSWidth(footprint)*.035) &&
                ![ordered[j-1].text hasSuffix:@"."];
            if (j>index && (Match(@"note",line.text) || Match(@"caption",line.text) ||
                step>font*1.58 || NSMinX(r)<left-3 || (!sameRow && !centeredTail && NSMinX(r)>left+MAX(38,font*4)))) break;
            PDTableCell *cell=MakeCell(line.selection,page,CGAffineTransformIdentity);
            if (!cell || fabs(cell.points-font)>MAX(.95,font*.12) || (!sameRow && NSHeight(r)>font*1.6)) break;
            if (j>index && !sameRow && NSWidth(footprint)>80 && NSMinX(r)>NSMaxX(footprint)-12) break;
            previousY=NSMidY(r);
            footprint=NSIsEmptyRect(footprint)?r:NSUnionRect(footprint,r);
            [source addObject:line.text];
            if (Match(@"damaged",line.text)) {
                flush();
                NSArray *bounds=Normalized(CGRectApplyAffineTransform(r,transform),display);
                NSDictionary *hold=@{@"text":line.text,@"rect":bounds,@"box":bounds,@"font_pt":@(font),
                    @"row":@(pieces.count),@"column":@0,@"row_span":@1,@"column_span":@1,
                    @"kind":@"note",@"align":@"left",@"rotation":@0,@"translate":@NO};
                [pieces addObjectsFromArray:NoteBesideSymbols(cell,hold,display,transform)];
            } else {
                if (plain.length+line.text.length>700) flush();
                if (plain.length) [plain appendString:@" "];
                [plain appendString:line.text];
                block=NSIsEmptyRect(block)?r:NSUnionRect(block,r);
            }
        }
        flush();
        if (!pieces.count || [pieces indexOfObjectPassingTest:^BOOL(NSDictionary *p,NSUInteger idx,BOOL *stop){return [p[@"translate"] boolValue];}] == NSNotFound) continue;
        // A raw PDF line can combine separate native spans, e.g. a bold "Note:" label.
        NSString *joined=[source componentsJoinedByString:@" "];
        for (NSString *raw in [page.string componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString *text=Clean(raw);
            if (text.length>3 && [joined containsString:text] && ![source containsObject:text]) [source addObject:text];
        }
        [result addObject:@{@"rect":Normalized(CGRectApplyAffineTransform(footprint,transform),display),
            @"rotation":@0,@"note_only":@YES,@"source_lines":source,@"cells":pieces}];
    }
    return result;
}

NSArray<NSDictionary *> *PDLayoutTables(PDFPage *page) {
    if (!page.pageRef || !page.numberOfCharacters) return @[];
    NSRect media = CGPDFPageGetBoxRect(page.pageRef, kCGPDFMediaBox);
    NSRect clipped = CGPDFPageGetBoxRect(page.pageRef, kCGPDFCropBox);
    NSRect crop = CGRectIsNull(clipped) ? media : NSIntersectionRect(media, clipped);
    if (NSWidth(crop) < 100 || NSHeight(crop) < 100) return @[];
    NSInteger rotation = ((CGPDFPageGetRotationAngle(page.pageRef) % 360) + 360) % 360;
    BOOL landscape = rotation % 180 != 0;
    NSRect display = NSMakeRect(0, 0, landscape ? NSHeight(crop) : NSWidth(crop), landscape ? NSWidth(crop) : NSHeight(crop));
    CGAffineTransform pageTransform = CGPDFPageGetDrawingTransform(page.pageRef, kCGPDFCropBox, display, 0, true);
    NSArray<PDTableLine *> *lines = NativeLines(page, crop);
    NSArray<NSValue *> *rules = nil;
    NSMutableArray<NSDictionary *> *tables = [NSMutableArray array];
    for (PDTableLine *line in lines) {
        if (!Match(@"caption", line.text)) continue;
        if (!rules) rules = PDPDFTableRules(page.pageRef, crop);
        if (rules.count < 2) break;
        NSDictionary *table = FindTable(line, lines, rules, page, display, pageTransform, rotation);
        if (table) [tables addObject:table];
        if (tables.count >= 5) break;
    }
    if (rotation == 0) [tables addObjectsFromArray:OutsideNotes(page,lines,tables,display,pageTransform)];
    return tables;
}

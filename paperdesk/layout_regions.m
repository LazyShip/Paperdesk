#import "layout_regions.h"
#import "layout_tables.h"
#import <AppKit/AppKit.h>

static BOOL FiniteRect(NSRect rect) {
    return isfinite(NSMinX(rect)) && isfinite(NSMinY(rect)) && isfinite(NSWidth(rect)) && isfinite(NSHeight(rect));
}

typedef struct {
    CGAffineTransform transforms[32];
    NSUInteger depth;
    NSUInteger overflow;
    CGPoint lastPoint;
    BOOL hasPoint;
    BOOL hasPathBounds;
    CGPoint pathMin, pathMax;
    CGPoint corners[5];
    NSUInteger cornerCount;
    __unsafe_unretained NSMutableArray<NSValue *> *lines;
    __unsafe_unretained NSMutableArray<NSValue *> *filled;
    __unsafe_unretained NSMutableArray<NSValue *> *flatFills;
    __unsafe_unretained NSMutableArray<NSValue *> *images;
    __unsafe_unretained NSMutableArray<NSValue *> *pendingLines;
    __unsafe_unretained NSMutableArray<NSValue *> *pendingRects;
    __unsafe_unretained NSMutableArray<NSValue *> *tableRules;
    __unsafe_unretained NSMutableArray<NSValue *> *pendingTableRules;
} Graphics;

static CGAffineTransform Transform(Graphics *state) { return state->transforms[state->depth]; }

static void SaveState(CGPDFScannerRef scanner, void *context) {
    Graphics *state = context;
    if (state->depth + 1 >= 32) { state->overflow++; return; }
    state->transforms[state->depth + 1] = Transform(state);
    state->depth++;
}

static void RestoreState(CGPDFScannerRef scanner, void *context) {
    Graphics *state = context;
    if (state->overflow) state->overflow--;
    else if (state->depth) state->depth--;
}

static void Concatenate(CGPDFScannerRef scanner, void *context) {
    Graphics *state = context;
    CGPDFReal n[6];
    for (NSInteger index = 5; index >= 0; index--) if (!CGPDFScannerPopNumber(scanner, &n[index])) return;
    CGAffineTransform matrix = CGAffineTransformMake(n[0], n[1], n[2], n[3], n[4], n[5]);
    if (!state->overflow) state->transforms[state->depth] = CGAffineTransformConcat(matrix, Transform(state));
}

static BOOL ReadPoint(CGPDFScannerRef scanner, Graphics *state, CGPoint *result) {
    CGPDFReal x, y;
    if (!CGPDFScannerPopNumber(scanner, &y) || !CGPDFScannerPopNumber(scanner, &x)) return NO;
    *result = CGPointApplyAffineTransform(CGPointMake(x, y), Transform(state));
    return isfinite(result->x) && isfinite(result->y) && !state->overflow;
}

static void TrackPath(Graphics *state, CGPoint point) {
    if (!state->hasPathBounds) {
        state->pathMin = state->pathMax = point;
        state->hasPathBounds = YES;
        return;
    }
    state->pathMin = CGPointMake(MIN(state->pathMin.x, point.x), MIN(state->pathMin.y, point.y));
    state->pathMax = CGPointMake(MAX(state->pathMax.x, point.x), MAX(state->pathMax.y, point.y));
}

static void Move(CGPDFScannerRef scanner, void *context) {
    Graphics *state = context;
    state->hasPoint = ReadPoint(scanner, state, &state->lastPoint);
    if (state->hasPoint) {
        if (state->hasPathBounds) state->cornerCount = 6;
        else { state->corners[0] = state->lastPoint; state->cornerCount = 1; }
        TrackPath(state, state->lastPoint);
    }
}

static void RecordTableRule(NSMutableArray<NSValue *> *rules, NSRect rect) {
    if (!rules || rules.count >= 720 || !FiniteRect(rect)) return;
    CGFloat length = MAX(NSWidth(rect), NSHeight(rect)), thickness = MIN(NSWidth(rect), NSHeight(rect));
    if (length >= 12 && thickness <= MIN(2.6, length / 9)) [rules addObject:[NSValue valueWithRect:rect]];
}

static void Line(CGPDFScannerRef scanner, void *context) {
    Graphics *state = context;
    CGPoint end;
    if (!ReadPoint(scanner, state, &end)) { state->hasPoint = NO; return; }
    if (state->cornerCount < 5) state->corners[state->cornerCount++] = end;
    else state->cornerCount = 6;
    if (state->hasPoint && state->pendingLines.count < 380 && fabs(end.y - state->lastPoint.y) < 1.2 && fabs(end.x - state->lastPoint.x) >= 36) {
        NSRect line = NSMakeRect(MIN(end.x, state->lastPoint.x), end.y, fabs(end.x - state->lastPoint.x), 0);
        [state->pendingLines addObject:[NSValue valueWithRect:line]];
    }
    if (state->hasPoint && state->pendingTableRules) {
        CGPoint start = state->lastPoint;
        RecordTableRule(state->pendingTableRules, NSMakeRect(MIN(start.x, end.x), MIN(start.y, end.y),
                        fabs(end.x - start.x), fabs(end.y - start.y)));
    }
    TrackPath(state, end);
    state->lastPoint = end;
    state->hasPoint = YES;
}

static void ReadCurve(CGPDFScannerRef scanner, Graphics *state, NSUInteger controlPoints) {
    state->cornerCount = 6;
    CGPoint end;
    if (!ReadPoint(scanner, state, &end)) return;
    TrackPath(state, end);
    for (NSUInteger i = 0; i < controlPoints; i++) {
        CGPoint control;
        if (!ReadPoint(scanner, state, &control)) return;
        TrackPath(state, control);
    }
    state->lastPoint = end;
    state->hasPoint = YES;
}

static void CubicCurve(CGPDFScannerRef scanner, void *context) { ReadCurve(scanner, context, 2); }
static void ShortCurve(CGPDFScannerRef scanner, void *context) { ReadCurve(scanner, context, 1); }

static void Rectangle(CGPDFScannerRef scanner, void *context) {
    Graphics *state = context;
    CGPDFReal x, y, w, h;
    if (!CGPDFScannerPopNumber(scanner, &h) || !CGPDFScannerPopNumber(scanner, &w) ||
        !CGPDFScannerPopNumber(scanner, &y) || !CGPDFScannerPopNumber(scanner, &x) || state->overflow) return;
    if (state->pendingRects.count >= 380) return;
    NSRect rect = CGRectApplyAffineTransform(CGRectStandardize(CGRectMake(x, y, w, h)), Transform(state));
    if (FiniteRect(rect)) [state->pendingRects addObject:[NSValue valueWithRect:rect]];
    state->hasPoint = NO;
}

static void EndPath(CGPDFScannerRef scanner, void *context) {
    Graphics *state = context;
    [state->pendingLines removeAllObjects];
    [state->pendingRects removeAllObjects];
    [state->pendingTableRules removeAllObjects];
    state->hasPoint = NO;
    state->hasPathBounds = NO;
    state->cornerCount = 0;
}

static void Stroke(CGPDFScannerRef scanner, void *context) {
    Graphics *state = context;
    for (NSValue *value in state->pendingTableRules) RecordTableRule(state->tableRules, value.rectValue);
    for (NSValue *line in state->pendingLines) {
        if (state->lines.count >= 380) break;
        [state->lines addObject:line];
    }
    for (NSValue *value in state->pendingRects) {
        NSRect rect = value.rectValue;
        if (state->tableRules) {
            RecordTableRule(state->tableRules, NSMakeRect(NSMinX(rect), NSMinY(rect), NSWidth(rect), 0));
            RecordTableRule(state->tableRules, NSMakeRect(NSMinX(rect), NSMaxY(rect), NSWidth(rect), 0));
            RecordTableRule(state->tableRules, NSMakeRect(NSMinX(rect), NSMinY(rect), 0, NSHeight(rect)));
            RecordTableRule(state->tableRules, NSMakeRect(NSMaxX(rect), NSMinY(rect), 0, NSHeight(rect)));
        }
        if (NSWidth(rect) < 36 || state->lines.count > 378) continue;
        [state->lines addObject:[NSValue valueWithRect:NSMakeRect(NSMinX(rect), NSMinY(rect), NSWidth(rect), 0)]];
        if (NSHeight(rect) > 4) {
            [state->lines addObject:[NSValue valueWithRect:NSMakeRect(NSMinX(rect), NSMaxY(rect), NSWidth(rect), 0)]];
        }
    }
    EndPath(scanner, state);
}

static BOOL RectangularPath(Graphics *state) {
    if (state->cornerCount != 4 && state->cornerCount != 5) return NO;
    if (state->cornerCount == 5 && !CGPointEqualToPoint(state->corners[0], state->corners[4])) return NO;
    for (NSUInteger i = 0; i < 4; i++) {
        CGPoint a = state->corners[i], b = state->corners[(i + 1) % 4];
        BOOL vertical = fabs(a.x - b.x) < .04, horizontal = fabs(a.y - b.y) < .04;
        if (vertical == horizontal) return NO;
    }
    return YES;
}

static void Fill(CGPDFScannerRef scanner, void *context) {
    Graphics *state = context;
    for (NSValue *value in state->pendingRects) {
        if (state->filled.count >= 300) break;
        NSRect rect = value.rectValue;
        RecordTableRule(state->tableRules, rect);
        if (NSWidth(rect) >= 18 && NSHeight(rect) >= 8) {
            [state->filled addObject:value];
            [state->flatFills addObject:value];
        }
    }
    if (state->hasPathBounds && state->filled.count < 300) {
        NSRect path = NSMakeRect(state->pathMin.x, state->pathMin.y,
            state->pathMax.x - state->pathMin.x, state->pathMax.y - state->pathMin.y);
        RecordTableRule(state->tableRules, path);
        if (NSWidth(path) >= 18 && NSHeight(path) >= 8) {
            NSValue *value = [NSValue valueWithRect:path];
            [state->filled addObject:value];
            if (RectangularPath(state)) [state->flatFills addObject:value];
        }
    }
    EndPath(scanner, state);
}

static void BoxObject(Graphics *state, NSRect bounds, NSMutableArray<NSValue *> *boxes) {
    if (boxes.count >= 300 || state->overflow) return;
    NSRect rect = CGRectApplyAffineTransform(bounds, Transform(state));
    if (FiniteRect(rect) && NSWidth(rect) >= 7 && NSHeight(rect) >= 7) [boxes addObject:[NSValue valueWithRect:rect]];
}

static void InlineImage(CGPDFScannerRef scanner, void *context) {
    Graphics *state = context;
    BoxObject(state, NSMakeRect(0, 0, 1, 1), state->images);
}

static void GraphicObject(CGPDFScannerRef scanner, void *context) {
    const char *name, *type;
    if (!CGPDFScannerPopName(scanner, &name)) return;
    CGPDFStreamRef stream;
    CGPDFObjectRef object = CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner), "XObject", name);
    if (!object || !CGPDFObjectGetValue(object, kCGPDFObjectTypeStream, &stream)) return;
    CGPDFDictionaryRef dictionary = CGPDFStreamGetDictionary(stream);
    if (!dictionary || !CGPDFDictionaryGetName(dictionary, "Subtype", &type)) return;
    Graphics *state = context;
    if (!strcmp(type, "Image")) BoxObject(state, NSMakeRect(0, 0, 1, 1), state->images);
    else if (!strcmp(type, "Form")) {
        CGPDFArrayRef box;
        CGPDFReal n[4];
        if (!CGPDFDictionaryGetArray(dictionary, "BBox", &box)) return;
        for (NSUInteger i = 0; i < 4; i++) if (!CGPDFArrayGetNumber(box, i, &n[i])) return;
        CGAffineTransform initial = Transform(state);
        CGPDFArrayRef matrix;
        CGPDFReal m[6];
        if (CGPDFDictionaryGetArray(dictionary, "Matrix", &matrix)) {
            for (NSUInteger i = 0; i < 6; i++) if (!CGPDFArrayGetNumber(matrix, i, &m[i])) return;
            state->transforms[state->depth] = CGAffineTransformConcat(CGAffineTransformMake(m[0], m[1], m[2], m[3], m[4], m[5]), initial);
        }
        BoxObject(state, NSMakeRect(n[0], n[1], n[2] - n[0], n[3] - n[1]), state->filled);
        state->transforms[state->depth] = initial;
    }
}

static void ProtectRuledAreas(NSArray<NSValue *> *lines, NSMutableArray<NSValue *> *protected) {
    NSMutableArray<NSMutableArray<NSValue *> *> *columns = [NSMutableArray array];
    for (NSValue *value in lines) {
        NSRect line = value.rectValue;
        NSMutableArray *found = nil;
        for (NSMutableArray *column in columns) {
            NSRect previous = [column.firstObject rectValue];
            if (fabs(NSMinX(previous) - NSMinX(line)) < 3.5 && fabs(NSMaxX(previous) - NSMaxX(line)) < 3.5) {
                found = column;
                break;
            }
        }
        if (found) [found addObject:value];
        else [columns addObject:[NSMutableArray arrayWithObject:value]];
    }
    for (NSArray<NSValue *> *column in columns) {
        if (column.count < 3) continue;
        NSArray<NSValue *> *sorted = [column sortedArrayUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
            CGFloat x = NSMinY(a.rectValue), y = NSMinY(b.rectValue);
            return x < y ? NSOrderedAscending : x > y ? NSOrderedDescending : NSOrderedSame;
        }];
        NSRect start = sorted.firstObject.rectValue;
        CGFloat top = NSMinY(start);
        NSUInteger count = 1;
        for (NSUInteger i = 1; i <= sorted.count; i++) {
            NSRect next = i < sorted.count ? sorted[i].rectValue : NSZeroRect;
            if (i == sorted.count || NSMinY(next) - top > 100) {
                if (count >= 3 && top - NSMinY(start) >= 12) {
                    NSRect box = NSMakeRect(NSMinX(start) - 2, NSMinY(start) - 2, NSWidth(start) + 4, top - NSMinY(start) + 4);
                    [protected addObject:[NSValue valueWithRect:box]];
                }
                start = next;
                count = 0;
            }
            if (NSMinY(next) - top > 2 || !count) count++;
            top = NSMinY(next);
        }
    }
}

static NSArray<NSValue *> *_Nullable ScanGraphics(CGPDFPageRef page, NSRect crop, NSMutableArray<NSValue *> *tableRules,
                                                  NSMutableArray<NSValue *> *flatFills) {
    if (!page) return @[];
    NSMutableArray *lines = [NSMutableArray array], *areas = [NSMutableArray array], *images = [NSMutableArray array];
    NSMutableArray *pendingLines = [NSMutableArray array], *pendingRects = [NSMutableArray array];
    NSMutableArray *pendingTableRules = tableRules ? [NSMutableArray array] : nil;
    Graphics state = {.transforms = {CGAffineTransformIdentity}, .lines = lines, .filled = areas, .flatFills = flatFills, .images = images,
        .pendingLines = pendingLines, .pendingRects = pendingRects, .tableRules = tableRules, .pendingTableRules = pendingTableRules};
    CGPDFContentStreamRef content = CGPDFContentStreamCreateWithPage(page);
    if (!content) return @[];
    CGPDFOperatorTableRef table = CGPDFOperatorTableCreate();
    CGPDFOperatorTableSetCallback(table, "q", SaveState);
    CGPDFOperatorTableSetCallback(table, "Q", RestoreState);
    CGPDFOperatorTableSetCallback(table, "cm", Concatenate);
    CGPDFOperatorTableSetCallback(table, "m", Move);
    CGPDFOperatorTableSetCallback(table, "l", Line);
    CGPDFOperatorTableSetCallback(table, "c", CubicCurve);
    CGPDFOperatorTableSetCallback(table, "v", ShortCurve);
    CGPDFOperatorTableSetCallback(table, "y", ShortCurve);
    CGPDFOperatorTableSetCallback(table, "re", Rectangle);
    CGPDFOperatorTableSetCallback(table, "S", Stroke);
    CGPDFOperatorTableSetCallback(table, "s", Stroke);
    CGPDFOperatorTableSetCallback(table, "f", Fill);
    CGPDFOperatorTableSetCallback(table, "f*", Fill);
    CGPDFOperatorTableSetCallback(table, "F", Fill);
    CGPDFOperatorTableSetCallback(table, "B", Fill);
    CGPDFOperatorTableSetCallback(table, "B*", Fill);
    CGPDFOperatorTableSetCallback(table, "b", Fill);
    CGPDFOperatorTableSetCallback(table, "b*", Fill);
    CGPDFOperatorTableSetCallback(table, "n", EndPath);
    CGPDFOperatorTableSetCallback(table, "Do", GraphicObject);
    CGPDFOperatorTableSetCallback(table, "BI", InlineImage);
    CGPDFScannerRef scanner = CGPDFScannerCreate(content, table, &state);
    BOOL complete = scanner && CGPDFScannerScan(scanner);
    if (scanner) CGPDFScannerRelease(scanner);
    CGPDFOperatorTableRelease(table);
    CGPDFContentStreamRelease(content);
    if (!complete) return nil;
    CGFloat fullArea = NSWidth(crop) * NSHeight(crop);
    // A page-wide fill alone (page background) is not a local picture or table.
    NSIndexSet *backgrounds = [areas indexesOfObjectsPassingTest:^BOOL(NSValue *value, NSUInteger index, BOOL *stop) {
        NSRect intersection = NSIntersectionRect(crop, value.rectValue);
        return NSWidth(intersection) * NSHeight(intersection) >= fullArea * 0.83;
    }];
    [areas removeObjectsAtIndexes:backgrounds];
    [areas addObjectsFromArray:images];
    ProtectRuledAreas(lines, areas);
    return areas;
}

NSArray<NSValue *> *PDPDFTableRules(CGPDFPageRef page, NSRect crop) {
    NSMutableArray<NSValue *> *rules = [NSMutableArray array];
    return ScanGraphics(page, crop, rules, nil) ? [rules copy] : @[];
}

static NSDictionary<NSString *, NSRegularExpression *> *Patterns(void) {
    static NSDictionary *result;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *label = @"^(?:fig(?:ure)?\\.?|table|chart|plate|scheme|panel|equation|eq\\.?|图|圖|表|公式)[ \\t]*\\.?[ \\t]*(?:\\([a-z]?[0-9一二三四五六七八九十]+\\)|[a-z]?[0-9一二三四五六七八九十]+)(?![\\p{L}\\p{N}])";
        NSDictionary *source = @{
            @"protected": @"^(?:(?:source|notes?|copyright|downloaded from|published by|keywords?|doi|(?:corresponding )?author(?: affiliations?)?)\\s*[:：]|©|copyright\\s+[0-9]{4}|all rights reserved|https?://|[0-9]{1,3}[.)]\\s+\\p{L}{2,25},)|(?:all rights reserved|\\[\\s*[jmcdraps]\\s*\\])(?:[.。\\s]|$)",
            @"caption": [label stringByAppendingString:@"(?![,;]?\\h+(?:panel\\h+[a-z][,:]?\\h+)?(?:(?:also|further)\\s+)?(?:examines?|evaluates?|presents?|shows?|reports?|summari[sz]es?|illustrates?|documents?|lists?|provides?|contains?|compares?|displays?|indicates?|suggests?|(?:can|may)\\s+be\\s+(?:seen|found)|(?:is|are|was|were)\\s+(?:shown|reported|presented|listed|discussed))\\b)"],
            @"referenceLead": @"(?:\\b(?:in|of|from|see(?:\\s+also)?|refer(?:s|red)?\\s+to)|参见|參見|详见|詳見)\\s*$",
            @"closedReference": [label stringByAppendingString:@"\\s*[\\)\\],;.!?。！？）】][.!?。！？]?\\s*$"],
            @"numericPrefix": @"^[\\[(]\\s*[0-9]{1,3}\\s*[\\])]",
            @"numericReferenceLead": @"\\b(?:columns?|rows?|models?|equations?|panels?|specifications?)\\s*(?:\\([0-9]{1,3}\\)\\s*[,，]?\\s*)*(?:(?:and|or)\\s*)?$",
            @"hypothesis": @"^H[1-9][0-9]{0,2}[a-z]?[.:)](?:\\s+|$)",
            @"hypothesisLabel": @"^H[1-9][0-9]{0,2}[a-z]?[.:)]$",
            @"shortProseEnd": @"^(?:\\p{Ll}[\\p{L}\\p{M}'’ -]{2,90}|\\p{Han}{2,30})[.!?。！？][’”'\"]?\\s*$",
            @"equation": @"^\\s*[+−-]\\s*(?:[α-ωΑ-Ω]\\s*[0-9_]|[α-ωΑ-Ω]\\p{L}{2,}[_;,])|[=<>≥≤≠≈≡∑∏∫√¹²³\\x{2070}-\\x{209F}\\x{FFFD}\\p{Co}]|\\(?cid:\\s*[0-9]+\\)?|\\\\(?:begin|frac|sqrt|alpha)\\b|\\\\[\\[(]|\\[[Pp][Dd]_", 
            @"inlineStatistic": @"(?<![\\p{L}\\p{N}_])(?:[ptzf]|p(?:[- ]value)|coefficient)\\s*(?:<=|>=|[=<>≥≤])\\s*[+−-]?(?:[0-9]+(?:[.,][0-9]+)?|[.,][0-9]+)(?:e[+−-]?[0-9]+)?(?=\\s*(?:[,;.)\\]]|$))",
            @"scientificToken": @"(?<![\\p{L}\\p{N}_])(?:CO[₂2]|R[²]|[α-ω𝛼-𝜔][₀-₉]+|[α-ω]\\s*=\\s*0)(?![\\p{L}\\p{N}_])",
            @"decimalCount": @"[0-9]+(?:[.,][0-9]+)*",
            @"protectedInlineValue": @"(?:[0-9]+\\x{FFFD}\\h*\\x{FFFD}[0-9]+\\x{FFFD}|[\\[(][0-9]+,\\h*[0-9]+[)\\]]\\h*\\x{FFFD}\\h*[CF]\\b|[\\x{FFFD}−+-]?\\d+(?:[.,]\\d+)?\\h*\\x{FFFD}\\h*[CF]\\b|[\\x{FFFD}\\p{Co}][0-9]+(?:[.,][0-9]+)?|\\([pN]¼[0-9]+(?:[.,][0-9]+)*\\)|[pN]¼[0-9]+(?:[.,][0-9]+)*)(?:[.,](?=\\s))?",
            @"comparativeValue": @"(?:(?<![\\p{L}\\p{N}_])[A-Za-z][A-Za-z0-9_]{0,24}\\h*|^)\\h*(?:<=|>=|[=<>≤≥])\\h*[+−-]?(?:[0-9]+(?:[.,][0-9]+)?|[.][0-9]+)",
            @"sentenceWords": @"\\b(?:the|and|with|this|that|we|our|whether|which|because|are|from|to|for|in|on|of|a|an|is|as)\\b",
            @"damagedTrailingNumber": @"(?<!\\S)[\\x{FFFD}\\p{Co}]+[ \\t]*[0-9]+(?:[.,][0-9]+)?(?=\\s*$)",
            @"damagedCitation": @"\\([A-Z][\\p{L}’'–-]{2,45}\\x{FFFD}\\s*$",
            @"definedTerm": @"\\b[A-Z][A-Za-z0-9_]{1,14}\\h*=(?=\\h*(?:[A-Za-z]|$))",
            @"sectionNumber": @"^[1-9][0-9]{0,2}(?:[.][0-9]{1,2}){1,4}[.]?$",
            @"openVariable": @"\\(\\p{L}[\\p{L}0-9_]{2,48}$",
            @"inlineIndexPrefix": @"^\\p{L}[\\p{L}0-9]{0,5}[;,][\\p{L}0-9]{1,5}\\)(?=\\s+\\p{Ll})",
            @"damagedNamePrefix": @"^\\p{Lu}[€\\x{FFFD}\\p{Co}]$",
            @"nameWithDate": @"^\\p{Ll}[\\p{L}\\p{M}'’\\-]{2,35}\\s*\\((?:19|20)[0-9]{2}[a-z]?\\)(?=\\s+\\p{Ll})",
            @"heading": @"^(?:(?:[0-9]{1,3}(?:\\.[0-9]+)*\\.?\\s+)?(?:abstract|introduction|background|results|discussion|methods?|materials and methods|methodology|conclusions?|appendix(?:\\s+[a-z0-9])?|limitations?|summary|acknowledg(?:e)?ments|funding|keywords?|references|bibliography|works cited|literature cited|reference list|摘\\s*要|前言|引言|绪论|緒論|结论|結論|讨论|討論|方法|结果|結果|附录|附錄|参考文献|參考文獻))\\s*[:：.。]?\\s*$",
            @"numberedHeading": @"^(?:(?:[1-9][0-9]{0,2}(?:\\.[0-9]{1,2}){0,4}\\.?)[ \\t]+|第\\s*[0-9一二三四五六七八九十]+\\s*[章节節][ \\t、.．]*)[\\p{L}].+$",
            @"adminHeading": @"^(?:(?:funding|acknowledg(?:e)?ments|declaration(?: of competing interest)?|financial disclosure(?: statement)?|disclosure statement|conflict(?:s)? of interests?|data availability|keywords?|作者贡献|利益冲突|致谢|基金项目|关\\s*键\\s*词)(?:\\s*[:：.。]|\\s*$)|disclosure\\s*(?:[:：]|[.。]?\\s*$))",
            @"affiliation": @"^(?:(?:[0-9]{1,2}[.)]?\\s+)?(?:school|department|faculty|university|college|institute|centre|center)\\s+(?:of|for|at)\\b|(?:submitted|accepted|received|revised)\\s*(?:[:：]|[0-9])|(?:doi|orcid)\\s*[:：]|^\\p{L}+@)",
            @"placeholderTitle": @"^(?:untitled\\b|microsoft word\\b|adobe acrobat\\b|document\\b|无标题|未命名)|\\.(?:pdf|docx?|tex)$",
            @"titleKey": @"[^\\p{L}\\p{N}]",
            @"end": @"(?:references(?:\\s+and\\s+notes)?|bibliography|works cited|literature cited|reference list|参考文献|參考文獻|参考书目|參考書目)[.。:：]?\\s*$",
            @"resume": @"^(?:(?:online\\s+)?appendi(?:x|ces)(?:\\s+(?:[a-z]|[0-9]+)[.、:： -].*)?|(?:supplementary materials?|supporting information)(?:\\s*[:：].*)?|(?:附录|附錄|补充材料|補充材料)(?:[.、:： -].*|[a-z0-9一二三四五六七八九十]+\\s*.*)?)$",
            @"word": @"[\\p{Latin}]{2,}",
            @"han": @"\\p{Han}",
            @"letters": @"\\p{L}",
            @"numbers": @"[0-9]",
            @"complete": @"[.!?。！？][’”'\"]?\\s*$",
            @"name": @"(?:^|\\s)\\p{Lu}\\p{Ll}{1,30}(?:[-’']\\p{Lu}?\\p{Ll}{1,30})?(?=\\s|,|$)",
            @"space": @"\\s+",
        };
        NSMutableDictionary *compiled = [NSMutableDictionary dictionary];
        for (NSString *key in source) {
            NSRegularExpressionOptions options = [@[@"name", @"shortProseEnd", @"inlineIndexPrefix", @"damagedNamePrefix", @"nameWithDate", @"definedTerm"] containsObject:key] ?
                0 : NSRegularExpressionCaseInsensitive;
            NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:source[key] options:options error:NULL];
            if (regex) compiled[key] = regex;
        }
        result = [compiled copy];
    });
    return result;
}

static NSUInteger Count(NSString *key, NSString *text) {
    return [Patterns()[key] numberOfMatchesInString:text options:0 range:NSMakeRange(0, text.length)];
}

static BOOL ProseContent(NSString *text, BOOL substantial) {
    NSUInteger letters = Count(@"letters", text);
    if (!letters || Count(@"protected", text)) return NO;
    NSUInteger words = Count(@"word", text);
    // A decimal coefficient with four significant digits is one statistic in a sentence.
    if (Count(@"numbers", text) > letters / 3) {
        if (words < 7) return NO;
        NSString *numbers = [Patterns()[@"decimalCount"] stringByReplacingMatchesInString:text options:0
                              range:NSMakeRange(0, text.length) withTemplate:@"0"];
        if (Count(@"numbers", numbers) > letters / 3) return NO;
    }
    if (Count(@"equation", text)) {
        NSString *rest = [Patterns()[@"inlineStatistic"] stringByReplacingMatchesInString:text options:0
                          range:NSMakeRange(0, text.length) withTemplate:@" "];
        if (words >= 6) {
            for (NSString *pattern in @[@"scientificToken", @"comparativeValue"]) {
                rest = [Patterns()[pattern] stringByReplacingMatchesInString:rest options:0
                               range:NSMakeRange(0, rest.length) withTemplate:@" "];
            }
        }
        if (Count(@"equation", rest)) return NO;
    }
    NSUInteger han = Count(@"han", text);
    NSUInteger names = Count(@"name", text);
    if (han < 7 && words >= 3 && names + 1 >= words && !Count(@"complete", text) &&
        !(words >= 9 && Count(@"sentenceWords",text) && Count(@"numbers",text) >= 4)) return NO;
    return substantial ? (words >= 8 && letters >= 28) || han >= 16 : (words >= 3 && letters >= 8) || han >= 6;
}

static BOOL Prose(NSString *text, BOOL substantial) {
    return !Count(@"caption", text) && !Count(@"numericPrefix", text) && ProseContent(text, substantial);
}

typedef struct {
    CGFloat points;
    BOOL bold;
    BOOL italic;
} Typography;

static Typography ReadTypography(PDFSelection *selection, NSRect bounds) {
    NSAttributedString *attributes = selection.attributedString;
    __block CGFloat total = 0;
    __block NSUInteger count = 0, bold = 0, italic = 0;
    [attributes enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, attributes.length) options:0
                        usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (![value isKindOfClass:NSFont.class]) return;
        NSFont *font = value;
        CGFloat points = font.pointSize;
        if (!isfinite(points) || points < 2 || points > 96) return;
        total += points * range.length;
        count += range.length;
        NSFontDescriptorSymbolicTraits traits = font.fontDescriptor.symbolicTraits;
        NSString *name = font.fontName.lowercaseString;
        if ((traits & NSFontDescriptorTraitBold) || [name containsString:@"bold"] || [name containsString:@"demi"] ||
            [name containsString:@"heavy"] || [name containsString:@"black"]) bold += range.length;
        if ((traits & NSFontDescriptorTraitItalic) || [name containsString:@"italic"] || [name containsString:@"oblique"]) italic += range.length;
    }];
    return (Typography){.points = count ? total / count : NSHeight(bounds) * 0.82,
                        .bold = count && bold * 2 >= count, .italic = count && italic * 2 >= count};
}

static void RecordLineSpan(PDFSelection *selection, PDFPage *page, NSRect crop, NSMutableArray<NSDictionary *> *lines) {
    NSString *text = [selection.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length || text.length > 320) return;
    NSRect bounds = [selection boundsForPage:page];
    if (!FiniteRect(bounds) || NSIsEmptyRect(bounds) || !NSContainsRect(NSInsetRect(crop, -1, -1), bounds)) return;
    if (NSWidth(bounds) < 5 || NSHeight(bounds) < 3 || NSHeight(bounds) > 56) return;
    Typography style = ReadTypography(selection, bounds);
    if (!isfinite(style.points) || style.points <= 0) return;
    [lines addObject:@{@"text":text, @"box":[NSValue valueWithRect:bounds], @"font_pt":@(style.points),
                       @"bold":@(style.bold), @"italic":@(style.italic)}];
}

static BOOL RecordSplitLine(PDFSelection *selection, PDFPage *page, NSRect crop, NSMutableArray<NSDictionary *> *lines,
                            NSUInteger boundary, BOOL proseAfter) {
    NSString *text = selection.string;
    if ([selection numberOfTextRangesOnPage:page] != 1 || !boundary || boundary >= text.length) return NO;
    NSRange source = [selection rangeAtIndex:0 onPage:page];
    if (source.location == NSNotFound || text.length > source.length) return NO;
    NSCharacterSet *spaces = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSUInteger leftEnd = boundary, rightStart = boundary, rightEnd = text.length;
    while (leftEnd && [spaces characterIsMember:[text characterAtIndex:leftEnd - 1]]) leftEnd--;
    while (rightStart < rightEnd && [spaces characterIsMember:[text characterAtIndex:rightStart]]) rightStart++;
    while (rightEnd > rightStart && [spaces characterIsMember:[text characterAtIndex:rightEnd - 1]]) rightEnd--;
    if (!leftEnd || rightEnd <= rightStart) return NO;
    NSRange rightRange = NSMakeRange(rightStart, rightEnd - rightStart);
    NSString *leftText = [text substringToIndex:leftEnd], *rightText = [text substringWithRange:rightRange];
    BOOL shortVariableLead = !proseAfter && Count(@"openVariable", rightText) && Prose(leftText, NO);
    if (proseAfter ? (!Prose(rightText, NO) || Count(@"word", rightText) < 7) : (!shortVariableLead && !Prose(leftText, YES))) return NO;
    PDFSelection *left = [page selectionForRange:NSMakeRange(source.location, leftEnd)];
    PDFSelection *right = [page selectionForRange:NSMakeRange(source.location + rightStart, rightRange.length)];
    if (![left.string isEqualToString:leftText] || ![right.string isEqualToString:rightText] ||
        NSMaxX([left boundsForPage:page]) + 0.5 > NSMinX([right boundsForPage:page])) return NO;

    // Only position verified prose. The PDF continues to display the adjoining glyphs.
    NSMutableArray<NSDictionary *> *pieces = [NSMutableArray arrayWithCapacity:2];
    RecordLineSpan(left, page, crop, pieces);
    RecordLineSpan(right, page, crop, pieces);
    if (pieces.count != 2) return NO;
    if (shortVariableLead) {
        NSMutableDictionary *lead = [pieces[0] mutableCopy];
        lead[@"split_prose"] = @YES;
        lead[@"inline_fragment"] = @YES;
        pieces[0] = lead;
    }
    if (proseAfter) {
        NSMutableDictionary *continuation = [pieces[1] mutableCopy];
        continuation[@"split_prose"] = @YES;
        pieces[1] = continuation;
    }
    [lines addObjectsFromArray:pieces];
    return YES;
}

static BOOL RecordProseAroundUnits(PDFSelection *selection, PDFPage *page, NSRect crop,
                                  NSMutableArray<NSDictionary *> *lines, NSArray<NSTextCheckingResult *> *units) {
    NSString *source = selection.string;
    if ([selection numberOfTextRangesOnPage:page] != 1 || Count(@"word", source) < (units.count>1 ? 3 : 5)) return NO;
    NSRange native = [selection rangeAtIndex:0 onPage:page];
    if (native.location == NSNotFound || source.length > native.length) return NO;
    NSMutableArray *pieces = [NSMutableArray array];
    CGFloat priorRight = -CGFLOAT_MAX;
    NSUInteger start = 0;
    for (NSUInteger i = 0; i <= units.count; i++) {
        NSRange unit = i < units.count ? units[i].range : NSMakeRange(source.length, 0);
        NSRange prose = NSMakeRange(start, unit.location - start);
        for (NSValue *value in @[[NSValue valueWithRange:prose], [NSValue valueWithRange:unit]]) {
            NSRange span = value.rangeValue;
            NSCharacterSet *spaces = NSCharacterSet.whitespaceAndNewlineCharacterSet;
            while (span.length && [spaces characterIsMember:[source characterAtIndex:span.location]]) { span.location++; span.length--; }
            while (span.length && [spaces characterIsMember:[source characterAtIndex:NSMaxRange(span) - 1]]) span.length--;
            if (!span.length) continue;
            PDFSelection *part = [page selectionForRange:NSMakeRange(native.location + span.location, span.length)];
            if (![part.string isEqualToString:[source substringWithRange:span]]) return NO;
            NSRect box = [part boundsForPage:page];
            if (NSMinX(box) < priorRight - .05) return NO;
            priorRight = NSMaxX(box);
            NSUInteger count = pieces.count;
            RecordLineSpan(part, page, crop, pieces);
            if (pieces.count == count) {
                if ([part.string rangeOfCharacterFromSet:NSCharacterSet.alphanumericCharacterSet].location != NSNotFound ||
                    NSIsEmptyRect(box) || !NSContainsRect(crop, box)) return NO;
                // PDFKit supplies a sub-five-point box for a lone parenthesis. Keep its original ink as a barrier.
                [pieces addObject:@{@"text":part.string, @"box":[NSValue valueWithRect:box], @"font_pt":@(NSHeight(box)*.85)}];
            }
            BOOL shortClause = Count(@"word", part.string) >= 2 && Count(@"letters", part.string) >= 6 &&
                !Count(@"numbers", part.string) && !Count(@"equation", part.string);
            BOOL shortStatistic = Count(@"word", part.string) >= 1 && Count(@"numbers", part.string) &&
                [part.string rangeOfString:@"\\b(?:for|and|below|above|coefficient|less|greater)\\b" options:NSRegularExpressionSearch|NSCaseInsensitiveSearch].location != NSNotFound;
            BOOL singleWord = [part.string rangeOfString:@"^[A-Za-z]{4,12}$" options:NSRegularExpressionSearch].location != NSNotFound;
            BOOL splitSentence = Count(@"word", part.string)>=4 && Count(@"sentenceWords", part.string)>=2 &&
                !Count(@"equation",part.string);
            if (span.location < unit.location && (Prose(part.string, NO) || shortClause || shortStatistic || splitSentence || singleWord)) {
                NSMutableDictionary *text = [pieces.lastObject mutableCopy];
                text[@"split_prose"] = @YES;
                if (shortClause || shortStatistic || splitSentence || singleWord) text[@"inline_fragment"] = @YES;
                pieces[count] = text;
            }
        }
        start = NSMaxRange(unit);
    }
    [lines addObjectsFromArray:pieces];
    return YES;
}

static void RecordLine(PDFSelection *selection, PDFPage *page, NSRect crop, NSMutableArray<NSDictionary *> *lines) {
    NSString *text = selection.string ?: @"";
    NSRange all = NSMakeRange(0, text.length);
    NSTextCheckingResult *variable = [Patterns()[@"openVariable"] firstMatchInString:text options:0 range:all];
    if (variable && [selection numberOfTextRangesOnPage:page] == 1) {
        NSRange span = [selection rangeAtIndex:0 onPage:page];
        NSUInteger end = NSMaxRange(span);
        NSString *source = page.string;
        if (end < source.length) {
            NSString *tail = [source substringWithRange:NSMakeRange(end, MIN(22, source.length - end))];
            if ([tail rangeOfString:@"^\\s*_\\s*\\p{L}{1,5}[;,]\\p{L}{1,5}\\)" options:NSRegularExpressionSearch].location != NSNotFound &&
                RecordSplitLine(selection, page, crop, lines, variable.range.location, NO)) return;
        }
    }
    NSArray *units = [Patterns()[@"protectedInlineValue"] matchesInString:text options:0 range:all];
    if (units.count && RecordProseAroundUnits(selection, page, crop, lines, units)) return;
    NSArray *damagedNames = [Patterns()[@"damagedCitation"] matchesInString:text options:0 range:all];
    if (damagedNames.count && RecordProseAroundUnits(selection, page, crop, lines, damagedNames)) return;
    if (Count(@"word", text) >= 6 && ([text.lowercaseString hasPrefix:@"where "] || [text containsString:@";"])) {
        NSArray *terms = [Patterns()[@"definedTerm"] matchesInString:text options:0 range:all];
        if (terms.count && RecordProseAroundUnits(selection, page, crop, lines, terms)) return;
    }
    NSTextCheckingResult *damage = [Patterns()[@"damagedTrailingNumber"] firstMatchInString:text options:0 range:all];
    if (damage && RecordSplitLine(selection, page, crop, lines, damage.range.location, NO)) return;
    NSDictionary *previous = lines.lastObject;
    if (previous) {
        NSRect left = [previous[@"box"] rectValue], right = [selection boundsForPage:page];
        CGFloat font = [previous[@"font_pt"] doubleValue], gap = NSMinX(right) - NSMaxX(left);
        if (fabs(NSMidY(left) - NSMidY(right)) <= 0.25 * font && gap >= -0.55 * font && gap <= 0.65 * font) {
            NSString *pattern = nil;
            if (Count(@"openVariable", previous[@"text"]) && gap >= 0) pattern = @"inlineIndexPrefix";
            if (Count(@"damagedNamePrefix", previous[@"text"]) && gap < 0) pattern = @"nameWithDate";
            NSTextCheckingResult *original = [Patterns()[pattern ?: @""] firstMatchInString:text options:0 range:all];
            if (original && RecordSplitLine(selection, page, crop, lines, NSMaxRange(original.range), YES)) return;
        }
    }
    RecordLineSpan(selection, page, crop, lines);
}

static NSArray<NSDictionary *> *ReadLines(PDFPage *page, NSRect crop) {
    NSUInteger length = MIN(page.numberOfCharacters, 22000);
    if (!length) return @[];
    PDFSelection *selection = [page selectionForRange:NSMakeRange(0, length)];
    NSMutableArray<NSDictionary *> *lines = [NSMutableArray array];
    for (PDFSelection *line in selection.selectionsByLine) {
        NSUInteger spans = [line numberOfTextRangesOnPage:page];
        if (spans <= 1) RecordLine(line, page, crop, lines);
        else for (NSUInteger i = 0; i < MIN(spans, 12); i++) {
            NSRange range = [line rangeAtIndex:i onPage:page];
            if (range.location != NSNotFound && range.length) RecordLine([page selectionForRange:range], page, crop, lines);
        }
        if (lines.count > 260) break;
    }
    return lines;
}

static NSRect Box(NSDictionary *line) { return [line[@"box"] rectValue]; }
static CGFloat FontPoints(NSDictionary *line) { return [line[@"font_pt"] doubleValue]; }

static void AllowShadedAbstract(NSArray<NSDictionary *> *lines, NSArray<NSValue *> *flatFills, NSMutableArray<NSValue *> *areas) {
    // Some publishers paint each line of an abstract on a separate rectangular stripe.
    // Only release touching flat fills in the column anchored by an explicit abstract heading.
    for (NSDictionary *line in lines) {
        NSString *heading = line[@"text"];
        if ([heading rangeOfString:@"^(?:abstract\\b|摘\\s*要)(?:\\s*[:：]|\\s*$)"
                            options:NSCaseInsensitiveSearch | NSRegularExpressionSearch].location == NSNotFound) continue;
        NSRect anchor = Box(line);
        for (NSValue *value in flatFills) {
            NSRect top = value.rectValue;
            if (!NSPointInRect(NSMakePoint(NSMidX(anchor), NSMidY(anchor)), top) ||
                fabs(NSMinX(anchor) - NSMinX(top)) > 18 || NSWidth(top) < 140 || NSHeight(top) > 32) continue;
            NSArray *ordered = [flatFills sortedArrayUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
                return [@(NSMaxY(b.rectValue)) compare:@(NSMaxY(a.rectValue))];
            }];
            NSMutableArray *stripes = [NSMutableArray arrayWithObject:value];
            CGFloat bottom = NSMinY(top);
            for (NSValue *part in ordered) {
                NSRect stripe = part.rectValue;
                if (fabs(NSMinX(stripe) - NSMinX(top)) > 1 || fabs(NSMaxX(stripe) - NSMaxX(top)) > 1 ||
                    fabs(NSMaxY(stripe) - bottom) > .8 || NSHeight(stripe) > 32) continue;
                [stripes addObject:part];
                bottom = NSMinY(stripe);
            }
            if (stripes.count < 4) continue;
            NSRect block = NSUnionRect(top, [stripes.lastObject rectValue]);
            NSUInteger proseLines = 0;
            for (NSDictionary *item in lines) {
                NSRect text = Box(item);
                if (NSContainsRect(NSInsetRect(block, -2, -2), text) && Prose(item[@"text"], YES)) proseLines++;
            }
            if (proseLines < 4) continue;
            for (NSValue *part in stripes) [areas removeObjectIdenticalTo:part];
            return;
        }
    }
}

static BOOL HasProtectedOverlap(NSRect box, NSArray<NSValue *> *areas) {
    for (NSValue *value in areas) {
        NSRect intersection = NSIntersectionRect(box, value.rectValue);
        if (NSWidth(intersection) > 1.5 && NSHeight(intersection) > 0.9) return YES;
    }
    return NO;
}

static NSArray<NSDictionary *> *JoinProseFragments(NSArray<NSDictionary *> *lines, NSArray<NSValue *> *areas) {
    NSMutableArray<NSDictionary *> *joined = [NSMutableArray arrayWithCapacity:lines.count];
    for (NSDictionary *line in lines) {
        NSDictionary *previous = joined.lastObject;
        if (previous) {
            NSRect left = Box(previous), right = Box(line);
            CGFloat font = MAX(FontPoints(previous), FontPoints(line));
            CGFloat gap = NSMinX(right) - NSMaxX(left);
            NSString *head = previous[@"text"], *tail = line[@"text"];
            NSRect combined = NSUnionRect(left, right);
            if (gap >= -0.3 && gap <= font * 0.65 && fabs(NSMidY(right) - NSMidY(left)) <= font * 0.23 &&
                fabs(FontPoints(line) - FontPoints(previous)) <= font * 0.18 &&
                (Prose(tail, NO) || (Count(@"sectionNumber",head) && Count(@"word",tail)>=2 && !Count(@"equation",tail))) &&
                !HasProtectedOverlap(combined, areas)) {
                BOOL hypothesis = Count(@"hypothesisLabel", head) != 0;
                BOOL afterInline = NSWidth(right) <= NSWidth(left) * 0.55 &&
                    [NSCharacterSet.lowercaseLetterCharacterSet characterIsMember:[tail characterAtIndex:0]] && Prose(head, YES);
                BOOL section = Count(@"sectionNumber",head) && !Count(@"complete",tail) && Count(@"word",tail) >= 2;
                if (section || hypothesis || afterInline) {
                    // PDFKit may split a prose line around a styled hypothesis label or inline notation.
                    NSMutableDictionary *merged = [((hypothesis || section) ? line : previous) mutableCopy];
                    merged[@"text"] = [NSString stringWithFormat:@"%@ %@", head, tail];
                    merged[@"box"] = [NSValue valueWithRect:combined];
                    [joined replaceObjectAtIndex:joined.count - 1 withObject:merged];
                    continue;
                }
            }
        }
        [joined addObject:line];
    }
    return joined;
}

static BOOL Joins(NSDictionary *last, NSDictionary *next, BOOL body) {
    NSRect previous = Box(last), current = Box(next);
    CGFloat font = MIN(FontPoints(last), FontPoints(next));
    CGFloat gap = NSMinY(previous) - NSMaxY(current);
    CGFloat step = NSMidY(previous) - NSMidY(current);
    CGFloat leftShift = NSMinX(current) - NSMinX(previous);
    CGFloat overlap = 0.46 * font;
    if (body && step >= 0.72 * font && fabs(leftShift) <= 0.34 * font &&
        fabs(NSWidth(previous) - NSWidth(current)) <= 0.12 * MAX(NSWidth(previous), NSWidth(current))) {
        // Inline sums and subscripts can extend PDFKit's glyph boxes into the next prose line.
        CGFloat extraHeight = MAX(NSHeight(previous), NSHeight(current)) - 1.2 * font;
        overlap += MIN(0.28 * font, MAX(0, extraHeight / 2));
    }
    if (fabs(FontPoints(last) - FontPoints(next)) > MAX(0.95, 0.15 * font) || gap < -overlap || gap > MAX(6, 0.71 * font)) return NO;
    if (step < 0.55 * font) return NO;
    CGFloat indent = Count(@"complete", last[@"text"]) ? 0.43 : 1.75;
    if (body && Count(@"hypothesis", last[@"text"])) indent = 2.6;
    return leftShift >= -1.8 * font && leftShift <= indent * font &&
           NSMinX(current) < NSMaxX(previous) - font;
}

static BOOL ContinuesProseReference(NSDictionary *previous, NSDictionary *line, BOOL numeric) {
    NSString *lead = numeric ? @"numericReferenceLead" : @"referenceLead";
    if (!previous || !Count(lead, previous[@"text"])) return NO;
    NSRect before = Box(previous), next = Box(line);
    CGFloat font = FontPoints(previous);
    CGFloat indent = NSMinX(before) - NSMinX(next);
    CGFloat baseline = NSMidY(before) - NSMidY(next);
    BOOL followsIndent = indent > 0 && indent <= 3 * font && baseline >= .85 * font && baseline <= 1.55 * font &&
        fabs(FontPoints(line) - font) <= .15 * font && fabs(NSMaxX(before) - NSMaxX(next)) <= .5 * font;
    if (!followsIndent && (fabs(indent) > .5 * font || !Joins(previous, line, YES))) return NO;
    NSString *text = line[@"text"];
    return (!numeric && Count(@"closedReference", text)) ||
        (NSWidth(next) >= 0.72 * NSWidth(before) && ProseContent(text, NO));
}

static BOOL ClosesProseLine(NSDictionary *previous, NSDictionary *line) {
    return previous && Count(@"shortProseEnd", line[@"text"]) && !Count(@"complete", previous[@"text"]) &&
        NSWidth(Box(line)) <= 0.78 * NSWidth(Box(previous)) && Joins(previous, line, YES);
}

static NSArray<NSNumber *> *Normalized(NSRect box, NSRect crop) {
    box = NSIntersectionRect(box, crop);
    CGFloat x = MAX(0, (NSMinX(box) - NSMinX(crop)) / NSWidth(crop));
    CGFloat y = MAX(0, (NSMaxY(crop) - NSMaxY(box)) / NSHeight(crop));
    return @[@(x), @(y), @(MIN(1 - x, NSWidth(box) / NSWidth(crop))), @(MIN(1 - y, NSHeight(box) / NSHeight(crop)))];
}

static NSString *TitleKey(NSString *text) {
    NSString *lowercase = text.lowercaseString;
    return [Patterns()[@"titleKey"] stringByReplacingMatchesInString:lowercase options:0
                   range:NSMakeRange(0, lowercase.length) withTemplate:@""];
}

static CGFloat BodyFont(NSArray<NSDictionary *> *lines) {
    NSUInteger weights[39] = {0};
    for (NSDictionary *line in lines) {
        CGFloat size = FontPoints(line);
        if (size < 6 || size > 19 || !Prose(line[@"text"], NO) || [line[@"bold"] boolValue]) continue;
        NSUInteger bucket = (NSUInteger)round(size * 2);
        weights[bucket] += MIN([line[@"text"] length], 120);
    }
    NSUInteger strongest = 0;
    for (NSUInteger i = 12; i < sizeof(weights) / sizeof(weights[0]); i++) {
        if (weights[i] > weights[strongest]) strongest = i;
    }
    return strongest ? strongest / 2.0 : 10;
}

static BOOL HeadingShape(NSString *text) {
    NSUInteger letters = Count(@"letters", text);
    NSUInteger han = Count(@"han", text), words = Count(@"word", text);
    return letters >= 3 && Count(@"numbers", text) <= letters && text.length <= 135 &&
        (words <= 19 || han >= 4) && !Count(@"equation", text) && !Count(@"protected", text) && !Count(@"caption", text) && !Count(@"numericPrefix", text) &&
        !Count(@"affiliation", text) && !Count(@"adminHeading", text);
}

// A short standalone heading can share the body font. Require clear space on both
// sides within its column; ordinary line endings and table entries should stay prose.
static BOOL IsolatedHeading(NSDictionary *line, NSArray<NSDictionary *> *lines, NSRect crop) {
    NSString *text = line[@"text"];
    NSRect box = Box(line);
    NSUInteger words = Count(@"word", text);
    if (words < 2 || words > 10 || text.length > 76 || NSWidth(box) > .68 * NSWidth(crop) ||
        ![NSCharacterSet.uppercaseLetterCharacterSet characterIsMember:[text characterAtIndex:0]] ||
        [text rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@",.;:()[]/%"]].location != NSNotFound) return NO;
    CGFloat above = CGFLOAT_MAX, below = CGFLOAT_MAX, nextFont = 0, font = FontPoints(line);
    for (NSDictionary *other in lines) {
        if (line == other) continue;
        NSRect r = Box(other);
        if (NSMaxX(r) <= NSMinX(box) || NSMinX(r) >= NSMaxX(box)) continue;
        CGFloat offset = NSMidY(r) - NSMidY(box);
        if (offset > font * .6) above = MIN(above, offset);
        if (offset < -font * .6 && -offset < below) { below = -offset; nextFont = FontPoints(other); }
    }
    return above > 1.45 * font && below < 3.2 * font &&
        (below > 1.45 * font || (font > 1.06 * nextFont && below > 1.08 * font));
}

static NSArray<NSDictionary *> *JoinKeywordColumn(NSArray<NSDictionary *> *lines, NSRect crop) {
    NSMutableArray *result = [NSMutableArray array];
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSDictionary *head = lines[i];
        NSString *label = [head[@"text"] lowercaseString];
        NSRect bounds = Box(head);
        if (![label isEqualToString:@"keywords"] || NSMinX(bounds) < NSMinX(crop) + .5 * NSWidth(crop)) {
            [result addObject:head];
            continue;
        }
        NSMutableArray *parts = [NSMutableArray arrayWithObject:head[@"text"]];
        NSRect previous = bounds;
        for (NSUInteger j = i+1; j < lines.count && parts.count < 12; j++) {
            NSDictionary *next = lines[j];
            NSRect r = Box(next);
            CGFloat gap = NSMinY(previous) - NSMaxY(r);
            if (fabs(NSMinX(r)-NSMinX(bounds)) > 3 || NSWidth(r) > .35*NSWidth(crop) ||
                gap < -1 || gap > .55*FontPoints(next) || Count(@"equation", next[@"text"]) || Count(@"heading", next[@"text"])) break;
            [parts addObject:next[@"text"]];
            bounds = NSUnionRect(bounds, r);
            previous = r;
        }
        if (parts.count > 2) {
            NSMutableDictionary *block = [head mutableCopy];
            block[@"text"] = [parts componentsJoinedByString:@" "];
            block[@"box"] = [NSValue valueWithRect:bounds];
            block[@"bold"] = @NO;
            block[@"keyword_column"] = @YES;
            [result addObject:block];
            i += parts.count-1;
        } else [result addObject:head];
    }
    return result;
}

static BOOL SameStyle(NSDictionary *a, NSDictionary *b) {
    CGFloat font = MIN(FontPoints(a), FontPoints(b));
    return fabs(FontPoints(a) - FontPoints(b)) <= MAX(0.9, 0.12 * font) &&
           [a[@"bold"] boolValue] == [b[@"bold"] boolValue] && [a[@"italic"] boolValue] == [b[@"italic"] boolValue];
}

static BOOL SameHeading(NSDictionary *last, NSDictionary *next) {
    NSRect previous = Box(last), current = Box(next);
    CGFloat font = MIN(FontPoints(last), FontPoints(next));
    CGFloat distance = NSMidY(previous) - NSMidY(current);
    return SameStyle(last, next) && !Count(@"numberedHeading", next[@"text"]) && !Count(@"heading", next[@"text"]) &&
        distance >= font * 0.62 && distance <= font * 1.9 &&
        (fabs(NSMinX(previous) - NSMinX(current)) <= font || fabs(NSMidX(previous) - NSMidX(current)) <= font * 1.5);
}

static NSDictionary *FindTitle(NSArray<NSDictionary *> *lines, NSRect crop, CGFloat normal, NSString *hint, NSArray<NSValue *> *areas) {
    NSString *key = hint.length && !Count(@"placeholderTitle", hint) ? TitleKey(hint) : @"";
    NSDictionary *best = nil;
    CGFloat strength = 0;
    for (NSDictionary *line in lines) {
        NSRect box = Box(line);
        CGFloat top = (NSMaxY(crop) - NSMaxY(box)) / NSHeight(crop);
        NSString *text = line[@"text"];
        CGFloat font = FontPoints(line);
        if (top > 0.25 || !HeadingShape(text) || Count(@"numberedHeading", text) || Count(@"heading", text) || HasProtectedOverlap(box, areas)) continue;
        NSString *candidate = TitleKey(text);
        BOOL exact = key.length >= 8 && [key isEqualToString:candidate];
        BOOL portion = candidate.length >= 12 && key.length > candidate.length && [key containsString:candidate];
        CGFloat score = 0;
        if (exact) score = 200 - 5 * top;
        else if (portion && font > MAX(11, normal * 1.05)) score = 100 - 5 * top;
        else if (top > 0.036 && font >= MAX(15, normal * 1.38) && !Count(@"complete", text) &&
                 (Count(@"word", text) >= 3 || Count(@"han", text) >= 8)) score = font - 30 * top;
        if (score > strength) { best = line; strength = score; }
    }
    return best;
}

static BOOL TitleContinuation(NSDictionary *line, NSDictionary *first, NSRect crop) {
    if (!first) return NO;
    if (line == first) return YES;
    CGFloat delta = NSMidY(Box(first)) - NSMidY(Box(line));
    CGFloat font = FontPoints(first);
    if (delta <= 0 || delta > font * 3.65 || !HeadingShape(line[@"text"]) || Count(@"heading", line[@"text"]) ||
        !SameStyle(first, line) || Count(@"numberedHeading", line[@"text"])) return NO;
    NSRect initial = Box(first), other = Box(line);
    return NSMinY(other) > NSMaxY(crop) - NSHeight(crop) * 0.28 &&
           (fabs(NSMinX(initial) - NSMinX(other)) <= font || fabs(NSMidX(initial) - NSMidX(other)) <= font * 1.5);
}

static BOOL EndsParagraph(NSArray<NSDictionary *> *group, NSDictionary *line) {
    if (group.count < 2) return NO;
    NSDictionary *last = group.lastObject;
    if (!Count(@"complete", last[@"text"])) return NO;
    CGFloat widest = 0;
    for (NSDictionary *piece in group) widest = MAX(widest, NSWidth(Box(piece)));
    NSRect previous = Box(last), current = Box(line);
    return NSWidth(previous) < 0.65 * widest && NSWidth(current) > 0.84 * widest && NSMinX(current) >= NSMinX(previous) - 2;
}

static NSString *SourceWithoutSpaces(NSString *text) {
    return [[text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] componentsJoinedByString:@""];
}

static BOOL FitsRegion(NSArray<NSDictionary *> *group, NSDictionary *line, NSArray<NSValue *> *areas, NSString *pageSource, BOOL body) {
    const NSUInteger sourceLimit = 1900;
    NSRect bounds = Box(line);
    NSUInteger length = [line[@"text"] length];
    NSMutableString *source = body ? [NSMutableString string] : nil;
    for (NSDictionary *part in group) {
        length += [part[@"text"] length] + 1;
        if (body && length > sourceLimit) return NO;
        bounds = NSUnionRect(bounds, Box(part));
        if (body) [source appendString:part[@"source_without_spaces"]];
    }
    if (HasProtectedOverlap(bounds, areas)) return NO;
    if (!body) return YES;
    // Some PDFs omit a narrow fragment from their geometric selection while keeping it in the page text.
    [source appendString:line[@"source_without_spaces"]];
    return [pageSource rangeOfString:source options:NSLiteralSearch].location != NSNotFound;
}

static NSDictionary *MakeRegion(NSArray<NSDictionary *> *group, NSString *role, NSRect crop, NSArray<NSValue *> *areas) {
    NSMutableArray *textLines = [NSMutableArray array];
    NSMutableArray *rects = [NSMutableArray array];
    NSRect bounds = NSZeroRect;
    CGFloat font = 0, leading = 0, precedingY = 0;
    NSUInteger steps = 0, bold = 0, italic = 0, totalLetters = 0;
    for (NSDictionary *line in group) {
        NSRect box = Box(line);
        bounds = NSIsEmptyRect(bounds) ? box : NSUnionRect(bounds, box);
        [rects addObject:Normalized(NSInsetRect(box, -0.3, -0.15), crop)];
        [textLines addObject:line[@"text"]];
        CGFloat points = FontPoints(line);
        font += points;
        CGFloat distance = precedingY - NSMidY(box);
        if (precedingY && distance > points * 0.65 && distance < points * 2.65) {
            leading += distance;
            steps++;
        }
        precedingY = NSMidY(box);
        NSUInteger count = [line[@"text"] length];
        totalLetters += count;
        if ([line[@"bold"] boolValue]) bold += count;
        if ([line[@"italic"] boolValue]) italic += count;
    }
    NSString *text = [textLines componentsJoinedByString:@" "];
    BOOL body = [role isEqualToString:@"body"];
    BOOL verifiedSplit = [group.firstObject[@"split_prose"] boolValue];
    BOOL shortInline = group.count == 1 && [group.firstObject[@"inline_fragment"] boolValue];
    BOOL singleSentence = Count(@"word",text) >= 8 && Count(@"letters",text) >= 35 && Count(@"sentenceWords",text) >= 2;
    if (body && !shortInline && ![group.firstObject[@"keyword_column"] boolValue] && (!ProseContent(text, !verifiedSplit) ||
        (!verifiedSplit && !singleSentence && group.count == 1 && !Count(@"complete", text) && Count(@"word", text) < 11 && Count(@"han", text) < 23))) return nil;
    if (HasProtectedOverlap(bounds, areas)) return nil;
    font /= group.count;
    NSMutableDictionary *region = [@{@"text":text, @"rect":Normalized(NSInsetRect(bounds, -0.3, -0.15), crop),
        @"font_pt":@(font), @"line_rects":rects, @"role":role, @"bold":(bold * 2 >= totalLetters ? @YES : @NO),
        @"italic":(italic * 2 >= totalLetters ? @YES : @NO)} mutableCopy];
    if (shortInline) region[@"inline_fragment"] = @YES;
    if (steps) region[@"line_height_pt"] = @(leading / steps);
    if (body && group.count > 1) {
        CGFloat indent = NSMinX(Box(group.firstObject)) - NSMinX(Box(group[1]));
        if (indent >= 1.25 && indent <= 1.9 * font) region[@"first_line_indent"] = @(indent);
    }
    return region;
}

NSArray<NSDictionary *> *PDLayoutRegions(PDFPage *page, BOOL firstPage, NSString *titleHint) {
    if (page.rotation % 360 != 0) return @[];
    CGPDFPageRef reference = page.pageRef;
    if (!reference) return @[];
    NSRect media = CGPDFPageGetBoxRect(reference, kCGPDFMediaBox);
    NSRect clipped = CGPDFPageGetBoxRect(reference, kCGPDFCropBox);
    NSRect crop = CGRectIsNull(clipped) ? media : NSIntersectionRect(media, clipped);
    if (!FiniteRect(crop) || NSWidth(crop) < 100 || NSHeight(crop) < 100) return @[];
    NSArray<NSDictionary *> *lines = ReadLines(page, crop);
    if (!lines.count) return @[];
    NSMutableArray<NSValue *> *flatFills = firstPage ? [NSMutableArray array] : nil;
    NSMutableArray<NSValue *> *areas = [ScanGraphics(reference, crop, nil, flatFills) mutableCopy];
    if (!areas) return @[];
    if (flatFills.count) AllowShadedAbstract(lines, flatFills, areas);
    lines = JoinProseFragments(lines, areas);
    if (firstPage) lines = JoinKeywordColumn(lines, crop);
    NSString *pageSource = SourceWithoutSpaces(page.string ?: @"");
    CGFloat normal = BodyFont(lines);
    NSDictionary *title = firstPage ? FindTitle(lines, crop, normal, titleHint, areas) : nil;
    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    BOOL references = NO;
    NSDictionary *previousCaption = nil;
    NSDictionary *previousBody = nil;
    NSUInteger captionLines = 0;
    for (NSDictionary *line in lines) {
        NSString *text = line[@"text"];
        NSRect box = Box(line);
        CGFloat font = FontPoints(line);
        BOOL named = Count(@"heading", text) != 0;
        if (named && Count(@"end", text)) references = YES;
        if (references && Count(@"resume", text)) references = NO;
        BOOL caption = Count(@"caption", text) != 0;
        BOOL numeric = Count(@"numericPrefix", text) != 0;
        BOOL continuedReference = (caption || numeric) && ContinuesProseReference(previousBody, line, numeric);
        if (!continuedReference && numeric && Count(@"word",text)>=9 && Count(@"sentenceWords",text)>=3 &&
            NSWidth(box) > NSWidth(crop)*.50 && ProseContent(text, YES)) continuedReference = YES;
        if (continuedReference && caption) caption = NO;
        BOOL closingProse = ClosesProseLine(previousBody, line);
        if (!caption && previousCaption && captionLines < 4 && !Count(@"complete", previousCaption[@"text"])) {
            caption = Joins(previousCaption, line, NO);
        }
        if (caption) {
            captionLines = previousCaption && Joins(previousCaption, line, NO) ? captionLines + 1 : 1;
            previousCaption = line;
        } else {
            previousCaption = nil;
        }
        BOOL margin = NSMaxY(box) > NSMaxY(crop) - NSHeight(crop) * 0.044 || NSMinY(box) < NSMinY(crop) + NSHeight(crop) * 0.033;
        BOOL isTitle = TitleContinuation(line, title, crop);
        BOOL titleCase = font >= normal * 1.07 && font >= normal + .7 && Count(@"name",text)>=2 &&
            Count(@"word",text)<=8 && !Count(@"numbers",text) && NSWidth(box)<.62*NSWidth(crop);
        BOOL styled = [line[@"bold"] boolValue] || [line[@"italic"] boolValue] || titleCase || font >= MAX(normal + 1.25, normal * 1.15);
        BOOL numbered = Count(@"numberedHeading", text) != 0 &&
            [text rangeOfString:@"^[0-9]+\\s+\\p{Ll}[\\p{Ll}’-]*\\)" options:NSRegularExpressionSearch].location == NSNotFound;
        BOOL known = named || Count(@"resume", text) != 0;
        BOOL looksLikeProseLine = NSWidth(box) > .52*NSWidth(crop) && Count(@"word", text) >= 7;
        BOOL isHeading = ![line[@"keyword_column"] boolValue] && HeadingShape(text) && !Count(@"end", text) && !Count(@"hypothesis", text) &&
            (known || (numbered && (styled || !Count(@"complete", text))) ||
             ((styled || IsolatedHeading(line, lines, crop)) && !looksLikeProseLine && text.length < 90 && !Count(@"complete", text) &&
              (Count(@"word", text) >= 2 || Count(@"han", text) >= 4)));
        BOOL unsafe = references || caption || (margin && !isTitle) || Count(@"end", text) || Count(@"adminHeading", text) ||
            HasProtectedOverlap(box, areas) || font < 6 || font > (isTitle ? 54 : isHeading ? 32 : 19);
        previousBody = nil;
        if (unsafe || (!isTitle && !isHeading && !continuedReference && !closingProse && ![line[@"inline_fragment"] boolValue] && !Prose(text, NO))) {
            [areas addObject:[NSValue valueWithRect:box]];
        } else {
            NSMutableDictionary *candidate = [line mutableCopy];
            candidate[@"role"] = isTitle ? @"title" : isHeading ? @"heading" : @"body";
            [candidates addObject:candidate];
            if (!isTitle && !isHeading) {
                candidate[@"source_without_spaces"] = SourceWithoutSpaces(text);
                previousBody = candidate;
            }
        }
    }
    NSMutableArray<NSMutableArray<NSDictionary *> *> *groups = [NSMutableArray array];
    for (NSDictionary *line in candidates) {
        NSMutableArray *best = nil;
        CGFloat bestGap = CGFLOAT_MAX;
        NSString *role = line[@"role"];
        BOOL isBody = [role isEqualToString:@"body"];
        for (NSMutableArray *group in groups) {
            NSDictionary *last = group.lastObject;
            if (![last[@"role"] isEqualToString:role] || (!isBody && group.count >= 3)) continue;
            CGFloat gap = NSMidY(Box(last)) - NSMidY(Box(line));
            BOOL joins = isBody ? Joins(last, line, YES) && !EndsParagraph(group, line) : SameHeading(last, line);
            if (gap < bestGap && joins && FitsRegion(group, line, areas, pageSource, isBody)) {
                best = group;
                bestGap = gap;
            }
        }
        if (best) [best addObject:line];
        else [groups addObject:[NSMutableArray arrayWithObject:line]];
    }
    NSMutableArray *regions = [NSMutableArray array];
    for (NSArray *group in groups) {
        NSDictionary *region = MakeRegion(group, group.firstObject[@"role"], crop, areas);
        if (region) [regions addObject:region];
    }
    return regions;
}

static NSString *MarginKey(NSDictionary *region) {
    NSString *text = region[@"text"];
    NSArray *rect = region[@"rect"];
    double y = [rect[1] doubleValue], h = [rect[3] doubleValue];
    if ([region[@"role"] isEqualToString:@"title"] || !text.length || text.length > 160 || h > 0.045 || (y >= 0.115 && y + h <= 0.885)) return nil;
    NSString *normalized = [Patterns()[@"space"] stringByReplacingMatchesInString:text.lowercaseString options:0 range:NSMakeRange(0, text.length) withTemplate:@" "];
    return [NSString stringWithFormat:@"%@ %@", y < 0.115 ? @"top" : @"bottom", normalized];
}

void PDRemoveRepeatedLayoutMargins(NSMutableArray<NSArray<NSDictionary *> *> *pages) {
    if (pages.count < 2) return;
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    for (NSArray *page in pages) {
        NSMutableSet<NSString *> *keys = [NSMutableSet set];
        for (NSDictionary *region in page) {
            NSString *key = MarginKey(region);
            if (key) [keys addObject:key];
        }
        for (NSString *key in keys) counts[key] = @([counts[key] unsignedIntegerValue] + 1);
    }
    NSUInteger minimum = MIN(4, MAX(2, pages.count / 3));
    for (NSUInteger i = 0; i < pages.count; i++) {
        NSArray *page = pages[i];
        NSIndexSet *repeated = [page indexesOfObjectsPassingTest:^BOOL(NSDictionary *region, NSUInteger index, BOOL *stop) {
            NSString *key = MarginKey(region);
            return key && [counts[key] unsignedIntegerValue] >= minimum;
        }];
        if (repeated.count) {
            NSMutableArray *prose = [page mutableCopy];
            [prose removeObjectsAtIndexes:repeated];
            pages[i] = prose;
        }
    }
}

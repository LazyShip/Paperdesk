#import "title.h"
#import <math.h>

static NSString *Text(id value) {
    return [value isKindOfClass:NSString.class] ? value : @"";
}

static NSRegularExpression *Regex(NSString *pattern) {
    return [NSRegularExpression regularExpressionWithPattern:pattern options:NSRegularExpressionCaseInsensitive error:NULL];
}

static BOOL Has(NSString *text, NSString *pattern) {
    return [Regex(pattern) numberOfMatchesInString:text options:0 range:NSMakeRange(0, text.length)] != 0;
}

static NSString *Replace(NSString *text, NSString *pattern, NSString *replacement) {
    return [Regex(pattern) stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:replacement];
}

static NSString *Clean(NSString *text) {
    text = [text precomposedStringWithCanonicalMapping];
    text = Replace(text, @"[\\p{Z}\\s]+", @" ");
    text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return Replace(text, @"[ \\*†‡]+$", @"");
}

static NSString *Signature(NSString *text) {
    NSString *folded = [text stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch
                                              locale:[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]];
    return Replace(folded, @"[^\\p{L}\\p{N}]", @"");
}

static BOOL Heading(NSString *text) {
    return Has(text, @"^(?:(?:[0-9]+\\.?\\s*)?(?:abstract|introduction|summary)(?:\\s*[:.：—–-]|$)|"
                     "(?:摘\\s*要|内容提要|引言|緒論|绪论)(?:\\s*[:.：—–-]|\\s|$))");
}

static BOOL Boilerplate(NSString *text) {
    return Has(text, @"^(?:https?://|www\\.|doi\\s*[:：]|arxiv\\s*[:：]|ssrn\\s*[:：]|copyright\\b|©|"
                     "(?:volume|vol\\.|issue|page)\\s*[0-9]|"
                     "(?:issn|isbn|j\\s*e\\s*l)\\b|"
                     "(?:keywords?|funding|correspondence|affiliations?|citation|to cite|recommended citation)\\s*[:：]|"
                     "(?:published|received|accepted|revised)\\s*(?:[:：]|\\d)|"
                     "(?:fig(?:ure)?\\.?|table|appendix|页码|图|表)\\s*[A-Z]?[0-9]+\\b|"
                     "第\\s*[0-9一二三四五六七八九十]+\\s*页|关键词\\s*[:：])|"
                     "^(?:editorial|original research|original article|review article|research article|article|open access|"
                     "research paper|discussion paper|conference paper|technical note|brief report|contents|table of contents)$|"
                     "\\b(?:working paper (?:series|no\\.?\\s*[0-9])|all rights reserved|available online|"
                     "contents lists available at|downloaded from|peer review under responsibility|credits? and permissions)\\b|"
                     "^(?:(?:the\\s+)?(?:journal of|international journal of|quarterly journal of|review of)"
                     "\\s+[\\p{L} &-]{3,65}|american economic review|econometrica|nature|science|plos one|"
                     "science advances|nature (?:human behaviour|communications|medicine)|"
                     "national bureau of economic research|working paper|working papers|arxiv preprint)"
                     "(?:\\s+[0-9][0-9\\s.,()/–—-]*)?$");
}

static BOOL Generated(NSString *text) {
    return Has(text, @"^(?:untitled\\b|microsoft word\\b|adobe acrobat\\b|powerpoint\\b|"
                     "latex(?:2e)?$|\\(anonymous\\)$|document(?:[ _-]?\\d+)?$|no title$|"
                     "无标题|未命名|新建文档|"
                     "(?:1-s2\\.0-|s2\\.0-|10\\.\\d{4,9}[/_]|[0-9]{4}\\.[0-9]{4,5}(?:v[0-9]+)?$)|"
                     "(?:fulltext|article|file|paper|manuscript)[-_ ]*\\d+$)|"
                     "\\.(?:pdf|docx?|tex|pptx?|indd)$|^\\d{3,}$|"
                     "^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$");
}

static BOOL Byline(NSString *text, NSString *authorSignature) {
    if (Has(text, @"^(?:by\\s|authors?\\s*[:：]|作者\\s*[:：])|@|"
                  "^(?:(?:faculty|school|department|institute|cent(?:er|re)|university|college) of|universit[éeä]t?)\\s+|"
                  "\\b(?:university(?: of)?|department of|school of|faculty of|"
                  "harvard university|national bureau of economic research|corresponding author)\\b"
                  "(?:$|[,.;@0-9])|(?:大学|学院|研究所|研究院)[\\p{P}\\s]*$")) return YES;
    if (authorSignature.length < 4 || text.length > 120) return NO;
    NSString *signature = Signature(text);
    return signature.length >= 4 && [authorSignature containsString:signature];
}

static BOOL Plausible(NSString *text, NSString *authorSignature) {
    if (text.length < 4 || text.length > 250 || Heading(text) || Boilerplate(text) || Generated(text) ||
        Byline(text, authorSignature)) return NO;
    if (Has(text, @"[\\p{Han}\\p{Hiragana}\\p{Katakana}\\p{Hangul}]{4}")) return YES;
    NSUInteger words = [Regex(@"\\p{L}[\\p{L}\\p{M}]+") numberOfMatchesInString:text options:0
                                                                       range:NSMakeRange(0, text.length)];
    return (words >= 2 && text.length >= 8) || (words == 1 && Has(text, @"^\\p{L}{8,}$"));
}

static BOOL TitleContinuation(NSString *text, NSString *author) {
    return Plausible(text, author) ||
           (text.length >= 3 && Has(text, @"^\\p{L}+[.!?]?$") && !Heading(text) &&
            !Boilerplate(text) && !Generated(text) && !Byline(text, author));
}

static double Number(NSDictionary *line, NSString *key) {
    id value = line[key];
    return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 0;
}

static NSArray<NSDictionary *> *OrderedLines(NSDictionary *extraction) {
    id raw = extraction[@"titleLines"];
    if (![raw isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSDictionary *> *lines = [NSMutableArray array];
    for (id item in raw) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *line = item;
        NSString *text = Clean(Text(line[@"text"]));
        double y = Number(line, @"y"), height = Number(line, @"h"), size = Number(line, @"size");
        if (text.length && isfinite(y) && isfinite(height) && isfinite(size) && y >= -.04 && y < .90 &&
            height > 0 && height <= .2 && size >= 2 && size <= 120) {
            NSMutableDictionary *clean = [line mutableCopy];
            clean[@"text"] = text;
            [lines addObject:clean];
        }
    }
    return [lines sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult vertical = [a[@"y"] compare:b[@"y"]];
        return vertical == NSOrderedSame ? [a[@"x"] compare:b[@"x"]] : vertical;
    }];
}

static double BodyFont(NSArray<NSDictionary *> *lines) {
    NSMutableArray<NSNumber *> *samples = [NSMutableArray array];
    for (NSDictionary *line in lines) {
        NSString *text = line[@"text"];
        double y = Number(line, @"y"), size = Number(line, @"size");
        if (y > .28 && text.length >= 14 && size >= 5 && size <= 24 && !Heading(text) && !Boilerplate(text)) {
            [samples addObject:@(size)];
        }
    }
    if (samples.count < 3) return 0;
    [samples sortUsingSelector:@selector(compare:)];
    return [samples[samples.count / 2] doubleValue];
}

static BOOL Follows(NSDictionary *previous, NSDictionary *next) {
    double size = Number(previous, @"size"), nextSize = Number(next, @"size");
    double diff = Number(next, @"y") - Number(previous, @"y");
    double h = MAX(Number(previous, @"h"), Number(next, @"h"));
    if (MIN(size, nextSize) / MAX(size, nextSize) < .81 || diff <= h * .45 || diff > MAX(.032, h * 1.9)) return NO;
    double left = Number(previous, @"x"), nextLeft = Number(next, @"x");
    double center = left + Number(previous, @"w") / 2, nextCenter = nextLeft + Number(next, @"w") / 2;
    return fabs(left - nextLeft) < .09 || fabs(center - nextCenter) < .085;
}

static BOOL OutsideTitleColumn(NSDictionary *first, NSDictionary *last, NSDictionary *candidate) {
    double firstWidth = Number(first, @"w"), lastWidth = Number(last, @"w"), width = Number(candidate, @"w");
    if (MIN(MIN(firstWidth, lastWidth), width) <= 0) return NO;
    double firstX = Number(first, @"x"), lastX = Number(last, @"x"), x = Number(candidate, @"x");
    double left = MIN(firstX, lastX), right = MAX(firstX + firstWidth, lastX + lastWidth);
    return x + width < left - .015 || x > right + .015;
}

static NSString *Join(NSString *start, NSString *next) {
    BOOL eastAsian = Has(start, @"[\\p{Han}\\p{Hiragana}\\p{Katakana}]$") &&
                     Has(next, @"^[\\p{Han}\\p{Hiragana}\\p{Katakana}]");
    return [start stringByAppendingFormat:@"%@%@", eastAsian ? @"" : @" ", next];
}

static NSString *PrintedTitle(NSArray<NSDictionary *> *lines, NSString *author, BOOL *dominant) {
    double body = BodyFont(lines), heading = .63;
    for (NSDictionary *line in lines) {
        double y = Number(line, @"y");
        if (y >= .02 && Heading(line[@"text"])) heading = MIN(heading, y);
    }
    NSString *best = @"";
    double bestScore = -INFINITY;
    for (NSUInteger index = 0; index < lines.count; index++) {
        NSDictionary *line = lines[index];
        NSString *text = line[@"text"];
        double y = Number(line, @"y"), size = Number(line, @"size");
        if (y >= heading || !Plausible(text, author)) continue;
        BOOL large = body ? size >= MAX(body + 2.3, body * 1.23) : size >= 18;
        NSString *combined = text;
        NSDictionary *last = line;
        NSUInteger titleLineCount = 1;
        for (NSUInteger next = index + 1; next < lines.count && titleLineCount < 4; next++) {
            NSDictionary *item = lines[next];
            double itemY = Number(item, @"y");
            if (itemY >= heading) break;
            if (OutsideTitleColumn(line, last, item)) {
                double gap = itemY - Number(last, @"y");
                if (gap <= MAX(.04, Number(last, @"h") * 2.4)) continue;
                break;
            }
            NSString *fragment = item[@"text"];
            if (!Follows(last, item) || !TitleContinuation(fragment, author) || (!large && [combined hasSuffix:@"."])) break;
            NSString *joined = Join(combined, fragment);
            if (joined.length > 250) break;
            combined = joined;
            last = item;
            titleLineCount++;
        }
        double relativeSize = body ? size / body : size / 12;
        double score = 1.9 * MIN(relativeSize, 2.15) + (large ? 1.05 : 0);
        score += y < .28 ? 1.0 : y < .44 ? .25 : -.85;
        score += y < .035 ? -.50 : 0;
        score += combined.length >= 18 && combined.length <= 160 ? .39 : 0;
        score += last != line ? .42 : 0;
        score -= combined.length > 120 && [combined hasSuffix:@"."] ? .8 : 0;
        if (score > bestScore) {
            best = combined;
            bestScore = score;
            *dominant = large && y < .49 && combined.length <= 220;
        }
    }
    return best;
}

static NSString *TextTitle(NSDictionary *extraction, NSString *author) {
    id pages = extraction[@"pages"];
    NSString *first = [pages isKindOfClass:NSArray.class] ? Text([pages firstObject]) : @"";
    NSArray *lines = [first componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    for (NSUInteger index = 0; index < MIN(lines.count, 14); index++) {
        NSString *line = Clean(Text(lines[index]));
        if (Heading(line)) break;
        if (Plausible(line, author) && line.length <= 175) return line;
    }
    return @"";
}

NSString *PDIdentifyTitle(NSDictionary *extraction, NSString *fallback) {
    NSString *author = Signature(Text(extraction[@"author"]));
    NSString *metadata = Clean(Text(extraction[@"title"]));
    BOOL validMetadata = Plausible(metadata, author);
    BOOL dominant = NO;
    NSString *printed = PrintedTitle(OrderedLines(extraction), author, &dominant);
    if (validMetadata) {
        if (!dominant || !printed.length) return metadata;
        NSString *document = Signature(metadata), *visible = Signature(printed);
        if ([document containsString:visible]) return metadata;
        return printed;
    }
    if (printed.length) return printed;
    NSString *text = TextTitle(extraction, author);
    return text.length ? text : fallback;
}

// Return one display line for a Chinese title, retaining spacing inside Latin terms.
NSString *PDCleanChineseTitle(NSString *text) {
    if (![text isKindOfClass:NSString.class] || text.length > 700 || !Has(text, @"\\p{Han}") ||
        Has(text, @"\\[\\[|\uFFFD|\uFFFC|^\\s*```")) return @"";
    NSString *clean = Clean(text);
    clean = Replace(clean, @"(?<=[\\p{Han}：，、]) +(?=\\p{Han})", @"");
    return clean.length <= 500 ? clean : @"";
}

BOOL PDTitleAlreadyChinese(NSString *title) {
    // Chinese titles may contain acronyms. Kana identifies Japanese source titles.
    if (Has(title, @"[\\p{Hiragana}\\p{Katakana}\\p{Hangul}]")) return NO;
    NSUInteger han = [Regex(@"\\p{Han}") numberOfMatchesInString:title options:0 range:NSMakeRange(0, title.length)];
    NSUInteger latinWords = [Regex(@"[a-z]{2,}") numberOfMatchesInString:title options:0 range:NSMakeRange(0, title.length)];
    return han >= 2 && han >= latinWords * 2;
}

static NSArray<NSString *> *NonemptyLines(NSString *text) {
    NSMutableArray *lines = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length) [lines addObject:trimmed];
    }
    return lines;
}

NSString *PDCachedChineseTitle(NSString *title, NSString *source, NSString *translation) {
    NSString *key = Signature(title);
    if (!key.length || !translation.length) return @"";
    if ([key isEqual:Signature(source)]) return PDCleanChineseTitle(translation);
    // Some older imports stored title, byline and abstract in one block. Reuse the title
    // only when both its start and the immediately following byline can be aligned.
    NSArray<NSString *> *src = NonemptyLines(source), *dst = NonemptyLines(translation);
    for (NSUInteger start = 0; start < MIN(src.count, 16); start++) {
        NSString *piece = @"";
        for (NSUInteger end = start; end < MIN(src.count, start+5); end++) {
            piece = [piece stringByAppendingString:Signature(src[end])];
            if (![key hasPrefix:piece]) break;
            if (![piece isEqual:key] || end+1 >= src.count) continue;
            NSString *byline = src[end+1];
            if (!Has(byline, @"^(?:[\\p{Lu}][\\p{L}’'.-]* +){1,4}[\\p{Lu}][\\p{L}’'.-]*[0-9*†‡, ]*$")) return @"";
            NSUInteger after = 0;
            if (start) {
                // A stable URL in a preceding publisher notice is also present in its translation.
                NSTextCheckingResult *match = [Regex(@"https?://[a-z0-9._~:/?#@!$&'()*+,;=%-]+") firstMatchInString:src[start-1] options:0 range:NSMakeRange(0, src[start-1].length)];
                if (!match) return @"";
                NSString *url = [src[start-1] substringWithRange:match.range];
                NSUInteger anchor = [dst indexOfObjectPassingTest:^BOOL(NSString *line, NSUInteger i, BOOL *stop) {
                    return [line containsString:url];
                }];
                if (anchor == NSNotFound) return @"";
                after = anchor+1;
            }
            for (NSUInteger i = after+1; i < MIN(dst.count, after+5); i++) {
                NSString *line = dst[i];
                BOOL sameByline = [Signature(line) isEqual:Signature(byline)];
                BOOL chineseByline = Has(line, @"^[\\p{Han}]{2,4}[0-9*†‡, ]*$");
                if (!sameByline && !chineseByline) continue;
                if (i+1 >= dst.count || !Has(dst[i+1], @"大学|学院|研究所|研究院|university|college|department|school|^摘要")) continue;
                NSString *candidate = [[dst subarrayWithRange:NSMakeRange(after,i-after)] componentsJoinedByString:@" "];
                if (Has(candidate, @"https?://|[。；]|摘要|电子邮|通讯作者|\\bISSN\\b")) return @"";
                return PDCleanChineseTitle(candidate);
            }
            return @"";
        }
    }
    return @"";
}

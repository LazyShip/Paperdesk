#import "translation_text.h"

static NSString *Trim(NSString *text) {
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSDictionary<NSString *, NSRegularExpression *> *Patterns(void) {
    static NSDictionary *patterns;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *sources = @{
            @"space": @"[\\p{Z}\\s]+",
            @"references": @"^(?:(?:[0-9]+\\.)*[0-9]+\\.?\\s+)?(?:references(?:\\s+and\\s+notes)?|bibliography|works cited|literature cited|reference list|参考文献|參考文獻|参考书目|參考書目|引用文献|引用文獻)[\\s:：.。]*$",
            @"resume": @"^(?:(?:online\\s+)?appendices[\\s:：.]*|(?:online\\s+)?appendix(?:\\s+(?:[a-z]|[0-9]+)(?:\\.[0-9]+)?(?:[\\s:：.、–—-].*)?|\\s*[:：].*)?|(?:supplementary materials?|supporting information)(?:\\s*[:：].*)?|chapter\\s+(?:[0-9]+|[ivxlcdm]+)(?:[\\s:：.、–—-].*)?|(?:附录|附錄|补充材料|補充材料)(?:[\\s:：.、–—-].*|[a-z0-9一二三四五六七八九十]+(?:[\\s:：.、–—-].*)?)?|第\\s*[0-9一二三四五六七八九十]+\\s*章.*)$",
            @"citation": @"^(?:\\[\\s*[0-9]{1,4}\\s*\\]|[0-9]{1,4}[.)、]\\s+\\p{L}|[\\p{L}'’.-]+,\\s*(?:[\\p{Lu}]\\.|[\\p{Lu}][\\p{L}-]+\\s*[,(]))|(?:https?://(?:dx\\.)?doi\\.org/|\\bdoi\\s*[:：]|\\b10\\.[0-9]{4,9}/\\S+)|\\((?:18|19|20)[0-9]{2}[a-z]?\\)\\s*[.,，。:]|\\[[jmcdraps]\\](?=[.。\\s]|$)",
            @"section": @"^(?:(?:[0-9]+\\.)*[0-9]+\\.?\\s+)?(?:abstract|introduction|background|results|discussion|methods?|materials and methods|methodology|conclusions?|limitations?|summary|keywords?|摘\\s*要|内容提要|前言|引言|绪论|緒論|结论|結論|讨论|討論|方法|结果|結果|关键词|關鍵詞)(?:$|\\s*[:：.。—–-])",
            @"caption": @"^(?:fig(?:ure)?\\.?|table|chart|equation|图|圖|表|公式)\\s*[a-z]?[0-9一二三四五六七八九十]+(?:[.\\s:：、]|$)",
            @"referenceStart": @"^(?:[\\[(]\\s*[0-9]+\\s*[\\])]|[0-9]+[.)、]\\s+)",
            @"explicitPage": @"^(?:page\\s+(?:[0-9]{1,5}|[ivxlcdm]+)(?:\\s*(?:of|[/／])\\s*[0-9]{1,5})?|第\\s*[0-9一二三四五六七八九十百]+\\s*页(?:\\s*[/／，,]\\s*共\\s*[0-9一二三四五六七八九十百]+\\s*页)?)$",
            @"plainPage": @"^(?:[–—-]\\s*)?[0-9]{1,4}(?:\\s*[–—-])?$",
            @"download": @"^(?:(?:this (?:article|paper|material) (?:was )?)?downloaded (?:from|by|on|at)\\b|downloaded\\s*:|for (?:personal|individual) use only[.!]?\\s*$|仅供个人(?:学习|使用)|下载自\\s*[:：])",
            @"reprints": @"^(?:for instructions on how to order reprints of this article\\b|(?:https?://)?(?:www\\.)?[a-z0-9.-]+/licensing/reprints\\.html?\\s*$|or contact us for further details\\s*:\\s*permissions@[a-z0-9.-]+\\s*$)",
            @"publisherArchive": @"^(?:the current issue and full text archive of this journal is available\\b|https?://(?:www\\.)?emerald\\.com/insight/[0-9x-]{8,11}\\.html?\\s*$)",
            @"contact": @"^(?:corresponding author\\s*[:：]?\\s*$|[^.!?。]{1,90}\\s+can be contacted at\\s*[:：]\\s*[^\\s@]+@[^\\s@]+\\s*$)",
            @"copyright": @"^(?:©\\s*(?=.{0,30}\\b[12][0-9]{3}\\b|\\p{L})|copyright\\s*(?:©|\\(c\\)|[12][0-9]{3}\\b|\\d{1,2}[-/]\\d{1,2}[-/])|all rights reserved[.!]?\\s*$|版权所有\\s*(?:©|[:：]|[12][0-9]{3}))",
            @"license": @"^(?:(?:this|the) (?:article|work|publication) is (?:an open access article (?:distributed|made available)|licensed|distributed)\\b.*(?:licen[cs]e|creative commons)|(?:this|the) (?:article|work|publication) is (?:an open access article )?(?:distributed under|licensed under)\\s*$|creative commons (?:attribution|licen[cs]e)\\b|https?://creativecommons\\.org/(?:licenses|publicdomain)/)",
            @"licenseContinuation": @"^(?:under the terms of (?:the|a)\\b|(?:the\\s+)?creative commons\\b|(?:licen[cs]e )?which permits\\b|unrestricted use,? distribution[ ,]|provided (?:that )?the original (?:author|article|work)\\b|as long as you give appropriate credit\\b|give appropriate credit\\b|and indicate if changes were made\\b|you may (?:share|adapt|use,? share)\\b|use,? reproduction and distribution\\b|unless indicated otherwise in a credit line\\b|to view a copy of this licen[cs]e\\b|https?://creativecommons\\.org/)",
            @"publication": @"^(?:doi\\s*[:：]\\s*10\\.[0-9]{4,9}/\\S+|https?://(?:dx\\.)?doi\\.org/10\\.[0-9]{4,9}/\\S+|(?:e-?issn|p-?issn|issn|isbn(?:-1[03])?)\\s*[:：]?\\s*[0-9x-]+|(?:received|accepted|revised|published(?: online)?|available online)\\s*[:：]?\\s*(?:[0-9]|(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\\b)[^.!?。]{1,170}|(?:volume|vol\\.?|issue)\\s*[0-9]+(?:\\s*[,;:/]\\s*(?:(?:issue|no\\.?|pages?)\\s*)?[0-9–—-]+)*(?:\\s*\\([12][0-9]{3}\\))?|(?:corresponding author|correspondence)\\s*[:：]\\s*[^.!?。]{1,100}@[a-z0-9.-]+|(?:收稿|修回|录用|刊出)日期\\s*[:：]\\s*[0-9][0-9\\s年月日./-]+)\\s*$",
            @"mastheadWord": @"^(?:(?-i:[\\p{Lu}][\\p{L}’&-]{1,20}(?: +[\\p{Lu}][\\p{L}’&-]{1,20}){0,2})|[0-9]{1,3},[0-9]{1,2})$",
            @"runningJournal": @"^(?:https?://)?[a-z0-9-]+(?:\\.[a-z0-9-]+){1,4}\\s+.{2,80}\\bvol\\.?\\s*\\d+[ ,;]+no\\.?\\s*\\d+[;, ]+\\s*(?:19|20)\\d{2}$",
            @"reviewDate": @"^(?:received|accepted|revised)\\s*:?\\s*\\d{1,2}\\s*(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\\s*(?:19|20)\\d{2}\\s*$",
            @"issueVolume": @"^vol\\.?\\s*\\d+\\s*[,]?\\s*no\\.?\\s*\\d+[a-z]?[,; ]+\\s*(?:19|20)\\d{2}$",
            @"issueDoi": @"^(?:(?:doi\\s*:?\\s*)|https?://(?:dx\\.)?doi\\.org/)10\\.\\d{4,9}/\\S+$",
            @"shortJournal": @"^[\\p{L}][\\p{L}\\p{N} &'’:,-]{3,90}$",
            @"issueDetails": @"^(?:pp?\\.\\s*[0-9]+[–—-][0-9]+|(?:(?:[ep][ –-]?)?issn\\s*:?\\s*)?\\d{4}[-–]\\d{3}[0-9x]|.{2,65}(?:publishers?|publishing|press)(?: limited| ltd\\.?)?)$",
            @"coverNotice": @"^(?:article info(?:rmation)?\\s*[:：]\\s*(?:received|accepted|published)|(?:online published|received|accepted)\\s*[:：]\\s*(?:[0-9]|jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)|(?:copyright|[©\\uFFFD])\\s*(?:©\\s*)?[12][0-9]{3}\\s+(?:by |the author)|(?:e.?issn|issn)\\s+[0-9X–-]{8,10}(?:\\s*[| ]\\s*e.?issn)|published by .{2,75}(?:press|publishing)|.{2,65}; vol\\. [0-9]+, no\\. [0-9]+; [12][0-9]{3}$)",
            @"frontEnd": @"^(?:abstract|摘\\s*要)(?:\\s*$|\\s*[:：.–—-])",
            @"firstPageLicense": @"^(?:(?:this |the )?article is published under the creative commons|reproduce, distribute, translate and create derivative works of this article|non.commercial purposes\\), subject to full attribution|terms of this licen[cs]e may be seen at https?://creativecommons\\.org/)",
            @"thesisCredit": @"^this study is based on research conducted for .{2,100}(?:phd|doctoral) thesis",
            @"disclosureNotice": @"^(?:declaration of interest statement|conflicts? of interests? statement)\\s*:",
            @"coverLicense": @"^(?:anyone may reproduce, distribute, translate and create derivative works of this article|this is an open access article distributed under the terms of)",
            @"coverLicenseWrap": @"^(?:commercial purposes\\), subject to full attribution|may be seen at https?://creativecommons\\.org/|creativecommons\\.org/licenses/|in a repository by the author\\(s\\))",
            @"coverCitation": @"^(?:recommended citation|how to cite (?:this|the) (?:article|paper))\\s*[:：]",
            @"coverContact": @"^\\*?(?:correspondence(?: to)?\\s*[:：].*(?:university|college|school|e-?mail|@)|contact\\s+.+@\\S+|e-?mail\\s*[:：]\\s*[^\\s@]+@)",
            @"addressWrap": @"^(?:[^\\s@]+@[^\\s@]+|[^!?。]{2,88}\\b[0-9]{4,6}\\s*,?\\s*[^,]{2,35}\\.?)$",
            @"individualByline": @"(?-i)^(?:[\\p{Lu}][\\p{L}.'’-]* +){1,3}[\\p{Lu}][\\p{L}.'’-]*[0-9*†‡]*$",
            @"numberedAffiliation": @"^[0-9]{1,2}\\s*[\\p{L}][^.!?。]{0,65}\\b(?:university|college|institute)\\b[^!?。]{0,90}$",
            @"paragraphEnd": @"[!?。；。;]|(?:\\p{L}[.)]\\s*$)",
            @"outerNumbers": @"^(?:[0-9]{1,4}\\s+)|(?:\\s+[0-9]{1,4})$",
            @"word": @"[\\p{L}\\p{M}]+",
            @"authorPrefix": @"^(?:by\\s+|authors?\\s*[:：]\\s*|作者\\s*[:：]\\s*)",
            @"affiliation": @"^(?:[0-9]{1,2}\\s*[.)]?\\s*|[*†‡]\\s*)?(?:(?:department|school|faculty|institute|university|cent(?:er|re)|college) of\\s+[^!?。]{3,100}|(?:\\p{Han}{2,25}(?:大学|大學|学院|學院|研究院|研究所))(?:[ 、，,].{1,55})?)$",
            @"nonAlnum": @"[^\\p{L}\\p{N}]",
        };
        NSMutableDictionary *result = [NSMutableDictionary dictionaryWithCapacity:sources.count];
        for (NSString *key in sources) {
            result[key] = [NSRegularExpression regularExpressionWithPattern:sources[key]
                     options:NSRegularExpressionCaseInsensitive error:NULL];
        }
        patterns = [result copy];
    });
    return patterns;
}

static BOOL Has(NSString *key, NSString *text) {
    return [Patterns()[key] firstMatchInString:text options:0 range:NSMakeRange(0, text.length)] != nil;
}

static NSString *Replace(NSString *key, NSString *text, NSString *replacement) {
    return [Patterns()[key] stringByReplacingMatchesInString:text options:0
                  range:NSMakeRange(0, text.length) withTemplate:replacement];
}

static NSString *Fold(NSString *text) {
    return [text stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch
                                    locale:[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]];
}

static NSArray<NSString *> *Lines(NSString *text) {
    return [[text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
            componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
}

typedef struct {
    NSUInteger first;
    NSUInteger last;
    NSUInteger count;
} PageEdges;

static PageEdges EdgesOf(NSArray<NSString *> *lines) {
    PageEdges edges = {.first = NSNotFound, .last = NSNotFound};
    for (NSUInteger i = 0; i < lines.count; i++) {
        if (!Trim(lines[i]).length) continue;
        if (edges.first == NSNotFound) edges.first = i;
        edges.last = i;
        edges.count++;
    }
    return edges;
}

static NSUInteger MarginDepth(PageEdges edges) {
    return MIN(3, MAX(1, edges.count / 4));
}

static NSString *RepeatedKey(NSString *line) {
    if (line.length < 5 || line.length > 115 || Has(@"paragraphEnd", line) ||
        Has(@"section", line) || Has(@"references", line) || Has(@"resume", line) ||
        Has(@"caption", line) || Has(@"referenceStart", line) ||
        [line rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"=≠≈≤≥∑∫→⇒"]].location != NSNotFound)
        return nil;
    NSString *key = Trim(Replace(@"space", Fold(line), @" "));
    NSString *withoutNumber = Trim(Replace(@"outerNumbers", key, @""));
    if (withoutNumber.length >= 4 && [withoutNumber rangeOfCharacterFromSet:NSCharacterSet.letterCharacterSet].location != NSNotFound)
        return withoutNumber;
    return key;
}

static void CountMargins(NSArray<NSString *> *lines, PageEdges edges, NSMutableDictionary<NSString *, NSNumber *> *counts, BOOL top) {
    if (edges.count < 2) return;
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSUInteger remaining = MarginDepth(edges);
    NSUInteger index = top ? edges.first : edges.last;
    for (;;) {
        NSString *line = Trim(lines[index]);
        if (line.length) {
            NSString *key = RepeatedKey(line);
            if (key && ![seen containsObject:key]) {
                [seen addObject:key];
                counts[key] = @([counts[key] unsignedIntegerValue] + 1);
            }
            if (--remaining == 0) return;
        }
        index = top ? index + 1 : index - 1;
    }
}

static BOOL NearMargin(NSUInteger preceding, NSUInteger following, NSUInteger depth) {
    return preceding < depth || following < depth;
}

static BOOL IsMarginLine(NSString *line, NSUInteger preceding, NSUInteger following, NSUInteger depth, NSUInteger threshold,
                         NSDictionary *headers, NSDictionary *footers, BOOL preserveTitle) {
    if (!NearMargin(preceding, following, depth) || preserveTitle) return NO;
    if (Has(@"explicitPage", line) || Has(@"publication", line) || Has(@"runningJournal", line)) return YES;
    if ((preceding == 0 || following == 0) && (preceding + following > 0) && Has(@"plainPage", line)) return YES;
    NSString *key = RepeatedKey(line);
    if (!key) return NO;
    return (preceding < depth && [headers[key] unsignedIntegerValue] >= threshold) ||
           (following < depth && [footers[key] unsignedIntegerValue] >= threshold);
}

static BOOL LooksLikeReferences(NSArray<NSArray<NSString *> *> *pages, NSUInteger page, NSUInteger line) {
    NSUInteger toInspect = 7;
    for (NSUInteger p = page; p < MIN(pages.count, page + 2); p++) {
        for (NSUInteger i = p == page ? line + 1 : 0; i < pages[p].count; i++) {
            NSString *text = Trim(pages[p][i]);
            if (!text.length || Has(@"explicitPage", text) || Has(@"plainPage", text) || Has(@"copyright", text) || Has(@"download", text)) continue;
            if (Has(@"resume", text) || Has(@"section", text)) return NO;
            if (Has(@"citation", text)) return YES;
            if (--toInspect == 0) return NO;
        }
    }
    return NO;
}

// Emerald and similar covers place journal/volume/pages/ISSN next to a DOI at the end of the
// extracted page. Require a complete bibliographic cluster before suppressing the journal line.
static NSIndexSet *CoverIssueLines(NSArray<NSString *> *lines) {
    NSMutableIndexSet *skip = [NSMutableIndexSet indexSet];
    for (NSUInteger i=0; i<lines.count; i++) {
        if (!Has(@"issueVolume", Trim(lines[i]))) continue;
        NSUInteger end=i+1;
        while (end<MIN(lines.count,i+8) && Has(@"issueDetails", Trim(lines[end]))) end++;
        if (end>=lines.count || !Has(@"issueDoi", Trim(lines[end]))) continue;
        NSUInteger start = i && Has(@"shortJournal",Trim(lines[i-1])) && !Has(@"section",Trim(lines[i-1])) ? i-1 : i;
        [skip addIndexesInRange:NSMakeRange(start,end-start+1)];
    }
    return skip;
}

// Build signatures from the short lines immediately above the publisher's download footer.
static NSSet<NSString *> *RepeatedMastheadWords(NSArray<NSArray<NSString *> *> *pages) {
    NSCountedSet *counts=[NSCountedSet set];
    for (NSArray<NSString *> *lines in pages) {
        NSMutableSet *seen=[NSMutableSet set];
        for (NSInteger i=(NSInteger)lines.count-1;i>=MAX(0,(NSInteger)lines.count-5);i--) {
            if (!Has(@"download",Trim(lines[i]))) continue;
            for (NSInteger j=i-1;j>=MAX(0,i-6);j--) {
                NSString *line=Trim(lines[j]);
                if (!line.length || Has(@"plainPage",line)) continue;
                if (!Has(@"mastheadWord",line) || Has(@"section",line)) break;
                [seen addObject:line];
            }
            break;
        }
        for (NSString *line in seen) [counts addObject:line];
    }
    NSMutableSet *result=[NSMutableSet set];
    for (NSString *line in counts) if ([counts countForObject:line]>=3) [result addObject:line];
    return result;
}

static NSIndexSet *MastheadLines(NSArray<NSString *> *lines, NSSet<NSString *> *words) {
    NSMutableIndexSet *skip=[NSMutableIndexSet indexSet];
    if (!words.count) return skip;
    for (NSUInteger i=0;i<lines.count;i++) {
        if (![words containsObject:Trim(lines[i])]) continue;
        NSUInteger end=i+1;
        while (end<lines.count && ([words containsObject:Trim(lines[end])] || Has(@"plainPage",Trim(lines[end])))) end++;
        BOOL atEdge=i<5 || end+5>=lines.count;
        if (atEdge || end-i>=3) [skip addIndexesInRange:NSMakeRange(i,end-i)];
        i=end-1;
    }
    return skip;
}

static NSIndexSet *CoverPublicationMatter(NSArray<NSString *> *lines, NSString *title) {
    NSMutableIndexSet *skip = [CoverIssueLines(lines) mutableCopy];
    NSString *key = Replace(@"nonAlnum", Fold(title), @"");
    for (NSUInteger i=0; key.length >= 6 && i<MIN(lines.count,24); i++) {
        NSMutableString *candidate = [NSMutableString string];
        for (NSUInteger j=i; j<MIN(lines.count,i+6); j++) {
            [candidate appendString:Replace(@"nonAlnum",Fold(lines[j]),@"")];
            if (![key hasPrefix:candidate]) break;
            if (![candidate isEqual:key]) continue;
            for (NSUInteger k=j+1; k<MIN(j+32,lines.count); k++) {
                NSString *line = Trim(lines[k]);
                if (Has(@"frontEnd",line)) {
                    [skip addIndexesInRange:NSMakeRange(0,i)];
                    [skip addIndexesInRange:NSMakeRange(j+1,k-j-1)];
                    return skip;
                }
                if (Has(@"section",line)) break;
            }
        }
    }
    return skip;
}

NSArray<NSString *> *PDTranslationBodyPages(NSArray<NSString *> *pages, NSString *title, NSString *author) {
    NSMutableArray<NSArray<NSString *> *> *source = [NSMutableArray arrayWithCapacity:pages.count];
    NSMutableDictionary<NSString *, NSNumber *> *headers = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *footers = [NSMutableDictionary dictionary];
    NSUInteger nonemptyPages = 0;
    for (NSString *page in pages) {
        NSArray<NSString *> *lines = Lines(page);
        [source addObject:lines];
        PageEdges edges = EdgesOf(lines);
        if (!edges.count) continue;
        nonemptyPages++;
        CountMargins(lines, edges, headers, YES);
        CountMargins(lines, edges, footers, NO);
    }

    NSUInteger threshold = MIN(5, MAX(2, (nonemptyPages + 3) / 4));
    NSString *foldedTitle = Trim(Replace(@"space", Fold(title), @" "));
    NSString *foldedAuthor = Replace(@"nonAlnum", Fold(author), @"");
    NSMutableArray<NSString *> *output = [NSMutableArray arrayWithCapacity:pages.count];
    NSSet *mastheadWords=RepeatedMastheadWords(source);
    BOOL references = NO;
    for (NSUInteger page = 0; page < source.count; page++) {
        NSArray<NSString *> *lines = source[page];
        NSMutableArray<NSString *> *body = [NSMutableArray arrayWithCapacity:lines.count];
        PageEdges edges = EdgesOf(lines);
        NSUInteger depth = MarginDepth(edges);
        NSUInteger preceding = 0;
        BOOL frontMatter = page == 0;
        BOOL inLicense = NO;
        BOOL afterContact = NO;
        NSUInteger citationEnd = 0;
        NSIndexSet *issueLines = page == 0 ? CoverPublicationMatter(lines,title) : nil;
        NSUInteger creditEnd = 0;
        NSIndexSet *mastheads=MastheadLines(lines,mastheadWords);
        for (NSUInteger i = 0; i < lines.count; i++) {
            NSString *line = Trim(lines[i]);
            if (!line.length) {
                if (!references && !inLicense && body.count) [body addObject:lines[i]];
                continue;
            }
            NSUInteger following = edges.count - ++preceding;
            BOOL preserveTitle = !page && preceding <= 5 && foldedTitle.length &&
                [Trim(Replace(@"space", Fold(line), @" ")) isEqualToString:foldedTitle];
            if (Has(@"section", line) || preceding > 18) frontMatter = NO;
            BOOL fromLicense = Has(@"license", line) || (page == 0 && Has(@"coverLicense", line)) ||
                (inLicense && (Has(@"licenseContinuation", line) || (page == 0 && Has(@"coverLicenseWrap", line))));
            inLicense = fromLicense;
            if (!preserveTitle && (fromLicense || Has(@"copyright", line) || Has(@"download", line) ||
                                   Has(@"reprints", line) || Has(@"publisherArchive", line) || Has(@"contact", line))) continue;
            if (page == 0 && !preserveTitle) {
                // Follow a printed citation only to its DOI or to the next labeled paper section.
                if (Has(@"coverCitation", line)) {
                    citationEnd = i;
                    for (NSUInteger j=i+1; j<MIN(lines.count,i+5); j++) {
                        NSString *next = Trim(lines[j]);
                        if (!next.length || Has(@"section", next)) { citationEnd=j-1; break; }
                        if ([next.lowercaseString containsString:@"doi.org/"]) { citationEnd=j; break; }
                    }
                    continue;
                }
                if (i && i <= citationEnd) continue;
                BOOL contact = Has(@"coverContact", line);
                BOOL contactWrap = afterContact && Has(@"addressWrap", line) && !Has(@"section", line);
                afterContact = contact && ([line hasSuffix:@","] || [line hasSuffix:@":"]);
                if (Has(@"thesisCredit",line)) {
                    for (NSUInteger j=i+1; j<MIN(lines.count,i+14); j++) {
                        if (Has(@"section",Trim(lines[j]))) break;
                        if (Has(@"disclosureNotice",Trim(lines[j]))) { creditEnd=j; break; }
                    }
                }
                if (contact || contactWrap || (creditEnd && i<=creditEnd) || [issueLines containsIndex:i] ||
                    Has(@"reviewDate",line) || Has(@"coverNotice",line) || Has(@"firstPageLicense",line) ||
                    Has(@"disclosureNotice",line)) continue;
            }
            if (!preserveTitle && [mastheads containsIndex:i] && !Has(@"section",line)) continue;
            if (references && Has(@"resume", line)) references = NO;
            if (!references && Has(@"references", line) && LooksLikeReferences(source, page, i)) references = YES;
            if (references) continue;
            if (IsMarginLine(line, preceding - 1, following, depth, threshold, headers, footers, preserveTitle)) continue;
            if (frontMatter && !preserveTitle) {
                NSString *possibleAuthor = Replace(@"nonAlnum", Fold(Replace(@"authorPrefix", line, @"")), @"");
                if (foldedAuthor.length >= 3 && [possibleAuthor isEqualToString:foldedAuthor]) continue;
                if (Has(@"individualByline", line) && i > 0 && i+1 < lines.count && Trim(lines[i-1]).length &&
                    [foldedTitle hasSuffix:Trim(Replace(@"space", Fold(lines[i-1]), @" "))] &&
                    (Has(@"affiliation", Trim(lines[i+1])) || Has(@"numberedAffiliation", Trim(lines[i+1])))) continue;
                if (Has(@"affiliation", line) || Has(@"numberedAffiliation", line) || Has(@"publication", line)) continue;
            }
            [body addObject:lines[i]];
        }
        [output addObject:Trim([body componentsJoinedByString:@"\n"])];
    }
    return output;
}

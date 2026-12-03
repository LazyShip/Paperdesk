#import "ligatures.h"
#import <zlib.h>

static NSRegularExpression *RE(NSString *pattern) {
    return [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
}
static NSString *Group(NSString *s, NSTextCheckingResult *m, NSUInteger n) {
    return [s substringWithRange:[m rangeAtIndex:n]];
}
static NSString *FontName(CGPDFDictionaryRef font) {
    const char *name = NULL;
    if (!CGPDFDictionaryGetName(font, "BaseFont", &name)) return @"";
    NSString *raw = @(name);
    NSRange plus = [raw rangeOfString:@"+"];
    return plus.location == 6 ? [raw substringFromIndex:7] : raw;
}

// Only accept simple fonts whose mapping explicitly identifies alphabetic ligatures.
static NSDictionary *LigatureFonts(CGPDFPageRef page) {
    CGPDFDictionaryRef resources, fonts;
    if (!CGPDFDictionaryGetDictionary(CGPDFPageGetDictionary(page), "Resources", &resources) ||
        !CGPDFDictionaryGetDictionary(resources, "Font", &fonts)) return nil;
    NSMutableDictionary *ordinary = [NSMutableDictionary dictionary], *ligatures = [NSMutableDictionary dictionary];
    CGPDFDictionaryApplyBlock(fonts, ^bool(const char *key, CGPDFObjectRef obj, void *ignored) {
        CGPDFDictionaryRef font;
        if (!CGPDFObjectGetValue(obj, kCGPDFObjectTypeDictionary, &font)) return true;
        NSString *name = FontName(font);
        const char *encoding = NULL;
        if (CGPDFDictionaryGetName(font, "Encoding", &encoding) && !strcmp(encoding, "WinAnsiEncoding") && name.length) {
            ordinary[name] = @(key);
            return true;
        }
        NSRange suffix = [name rangeOfString:@"+" options:NSBackwardsSearch];
        CGPDFStreamRef map;
        if (suffix.location == NSNotFound || !CGPDFDictionaryGetStream(font, "ToUnicode", &map)) return true;
        NSData *data = CFBridgingRelease(CGPDFStreamCopyData(map, NULL));
        if (!data || data.length > 32768) return true;
        NSString *cmap = [[NSString alloc] initWithData:data encoding:NSASCIIStringEncoding];
        if (!cmap || [cmap containsString:@"beginbfrange"]) return true;
        NSMutableDictionary *letters = [NSMutableDictionary dictionary];
        NSArray *blocks = [RE(@"(?s)beginbfchar\\b(.*?)endbfchar") matchesInString:cmap options:0 range:NSMakeRange(0,cmap.length)];
        for (NSTextCheckingResult *block in blocks) {
            for (NSTextCheckingResult *pair in [RE(@"<([0-9A-Fa-f]{2})>\\s*<([0-9A-Fa-f]{4})>") matchesInString:cmap options:0 range:[block rangeAtIndex:1]]) {
                NSInteger code = strtol(Group(cmap,pair,1).UTF8String, NULL, 16);
                NSUInteger scalar = strtoul(Group(cmap,pair,2).UTF8String, NULL, 16);
                if (scalar == 0xfffd) continue;
                if (scalar < 0xfb00 || scalar > 0xfb04) return true;
                letters[@(code)] = @[@"ff",@"fi",@"fl",@"ffi",@"ffl"][scalar-0xfb00];
            }
        }
        if (letters.count) ligatures[@(key)] = @[[name substringToIndex:suffix.location], letters];
        return true;
    }, NULL);
    NSMutableDictionary *eligible = [NSMutableDictionary dictionary];
    for (NSString *font in ligatures) {
        NSString *fallback = ordinary[ligatures[font][0]];
        if (fallback && [RE(@"^[A-Za-z0-9_+.-]+$") firstMatchInString:fallback options:0 range:NSMakeRange(0,fallback.length)])
            eligible[font] = @[fallback, ligatures[font][1]];
    }
    return eligible;
}

static BOOL OutsideString(NSString *text, NSUInteger position, NSUInteger *cursor, NSUInteger *depth, BOOL *comment, BOOL *hex) {
    for (NSUInteger i=*cursor;i<position;i++) {
        unichar c=[text characterAtIndex:i];
        if (*comment) { if (c=='\r'||c=='\n') *comment=NO; continue; }
        if (*hex) { if (c=='>') *hex=NO; continue; }
        if (*depth) {
            if (c=='\\') { i++; continue; }
            if (c=='(') (*depth)++;
            if (c==')') (*depth)--;
        } else if (c=='%') *comment=YES;
        else if (c=='(') *depth=1;
        else if (c=='<') {
            if (i+1<position && [text characterAtIndex:i+1]=='<') i++;
            else *hex=YES;
        }
    }
    *cursor=position;
    return !*depth && !*comment && !*hex;
}

static NSData *Rewritten(NSData *stream, NSDictionary *fonts) {
    NSString *raw=[[NSString alloc] initWithData:stream encoding:NSISOLatin1StringEncoding];
    if (!raw.length || raw.length > 4000000) return nil;
    // Only a single encoded glyph shown after a known font switch and optional
    // positioning is eligible. Inline images have their own binary token grammar.
    if ([RE(@"(?<!\\S)BI(?=\\s)") firstMatchInString:raw options:0 range:NSMakeRange(0,raw.length)]) return nil;
    static NSRegularExpression *runs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        runs=RE(@"/([A-Za-z0-9_.+-]+)\\s+([-+.0-9]+)\\s+Tf\\s+(?:(?:(?:[-+.0-9]+\\s+){1,6}(?:Tc|Tw|Tz|Ts|TL|Tm|Td|TD)|T\\*)\\s+)*(\\(\\\\([0-7]{3})\\)\\s*Tj)(?=\\s|$)");
    });
    NSMutableString *updated=[NSMutableString stringWithCapacity:raw.length];
    NSUInteger copied=0, cursor=0, depth=0;
    BOOL comment=NO, hex=NO;
    for (NSTextCheckingResult *match in [runs matchesInString:raw options:0 range:NSMakeRange(0,raw.length)]) {
        NSString *font=Group(raw,match,1);
        NSArray *pair=fonts[font];
        if (!pair || !OutsideString(raw,match.range.location,&cursor,&depth,&comment,&hex)) continue;
        NSString *letters=pair[1][@(strtol(Group(raw,match,4).UTF8String,NULL,8))];
        if (!letters.length) continue;
        NSRange show=[match rangeAtIndex:3];
        [updated appendString:[raw substringWithRange:NSMakeRange(copied,show.location-copied)]];
        NSString *size=Group(raw,match,2);
        [updated appendFormat:@"/%@ %@ Tf (%@) Tj /%@ %@ Tf",pair[0],size,letters,font,size];
        copied=NSMaxRange(show);
    }
    if (!copied) return nil;
    [updated appendString:[raw substringFromIndex:copied]];
    return [updated dataUsingEncoding:NSISOLatin1StringEncoding];
}

static void Add(NSMutableData *data,NSString *s) { [data appendData:[s dataUsingEncoding:NSASCIIStringEncoding]]; }

PDFDocument *PDDocumentWithReadableLigatures(PDFDocument *original, NSURL *originalURL) {
    if (original.isEncrypted) return original;
    NSUInteger revisedBytes = 0;
    BOOL orphanedEquation = NO;
    NSRegularExpression *numberAlone = RE(@"(?i)(?:equation|model|test)\\b[^:\\n]{0,100}:\\s*\\([0-9]{1,3}\\)\\s*where\\b");
    NSMutableDictionary<NSNumber *,NSMutableDictionary<NSData *,NSData *> *> *revisions=[NSMutableDictionary dictionary];
    for (NSUInteger page=0;page<original.pageCount;page++) {@autoreleasepool {
        CGPDFPageRef ref=[original pageAtIndex:page].pageRef;
        if (!ref) continue;
        NSDictionary *fonts=LigatureFonts(ref);
        if (!fonts.count) continue;
        if (!orphanedEquation) {
            NSString *text = [original pageAtIndex:page].string;
            orphanedEquation = [numberAlone firstMatchInString:text options:0 range:NSMakeRange(0,text.length)] != nil;
        }
        CGPDFDictionaryRef pageDict=CGPDFPageGetDictionary(ref);
        CGPDFArrayRef contents=NULL; CGPDFStreamRef single=NULL;
        if (!CGPDFDictionaryGetArray(pageDict,"Contents",&contents) && !CGPDFDictionaryGetStream(pageDict,"Contents",&single)) continue;
        size_t count=contents ? CGPDFArrayGetCount(contents):1;
        for (size_t i=0;i<count;i++) {
            CGPDFStreamRef chunk=single;
            if (contents && !CGPDFArrayGetStream(contents,i,&chunk)) continue;
            CGPDFInteger length=0; const char *filter=NULL;
            CGPDFDictionaryRef dict=CGPDFStreamGetDictionary(chunk);
            if (!CGPDFDictionaryGetInteger(dict,"Length",&length) || length<1 || length>2000000 ||
                !CGPDFDictionaryGetName(dict,"Filter",&filter) || strcmp(filter,"FlateDecode")) continue;
            NSData *decoded=CFBridgingRelease(CGPDFStreamCopyData(chunk,NULL));
            if (!decoded.length || decoded.length>4000000) continue;
            NSData *changed=Rewritten(decoded,fonts);
            if (!changed) continue;
            NSMutableDictionary *sameLength=revisions[@(length)];
            if (!sameLength) revisions[@(length)]=sameLength=[NSMutableDictionary dictionary];
            if (sameLength[decoded] && ![sameLength[decoded] isEqual:changed]) return original;
            if (!sameLength[decoded]) revisedBytes += decoded.length + changed.length;
            if (revisedBytes > 48 * 1024 * 1024) return original;
            sameLength[decoded]=changed;
        }
    }}
    if (!revisions.count) return original;
    NSData *file=[NSData dataWithContentsOfURL:originalURL options:NSDataReadingMappedIfSafe error:NULL];
    if (!file.length || file.length>48*1024*1024) return original;
    NSString *pdf=[[NSString alloc] initWithData:file encoding:NSISOLatin1StringEncoding];
    // Append a private incremental revision only for conventional xrefs. Each
    // selected object must be live in that xref and decompress byte-for-byte to
    // the exact page stream handed to us by Core Graphics.
    NSRange ending=[pdf rangeOfString:@"startxref" options:NSBackwardsSearch];
    if (ending.location==NSNotFound) return original;
    NSScanner *tail=[NSScanner scannerWithString:[pdf substringFromIndex:NSMaxRange(ending)]];
    NSInteger start;
    if (![tail scanInteger:&start]) return original;
    if (start<0 || (NSUInteger)start >= ending.location || ending.location - (NSUInteger)start < 5 || ![[pdf substringWithRange:NSMakeRange(start,4)] isEqual:@"xref"]) return original;
    NSString *xref=[pdf substringWithRange:NSMakeRange(start,ending.location-start)];
    NSRange t=[xref rangeOfString:@"trailer" options:NSBackwardsSearch];
    if (t.location==NSNotFound || t.location<4) return original;
    NSString *trailer=[xref substringFromIndex:NSMaxRange(t)];
    if ([trailer containsString:@"/Encrypt"]) return original;
    NSTextCheckingResult *root=[RE(@"/Root\\s+(\\d+\\s+\\d+\\s+R)") firstMatchInString:trailer options:0 range:NSMakeRange(0,trailer.length)];
    NSTextCheckingResult *size=[RE(@"/Size\\s+(\\d+)") firstMatchInString:trailer options:0 range:NSMakeRange(0,trailer.length)];
    if (!root || !size) return original;
    NSScanner *scan=[NSScanner scannerWithString:[xref substringWithRange:NSMakeRange(4,t.location-4)]];
    NSMutableData *output=[file mutableCopy]; Add(output,@"\n");
    NSMutableString *sections=[NSMutableString string];
    NSRegularExpression *header=RE(@"^(\\d+)\\s+(\\d+)\\s+obj\\s*<<([^<>]{1,256})>>\\s*stream(?:\\r\\n|\\n|\\r)");
    NSArray *rootParts = [Group(trailer,root,1) componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSInteger catalogNumber = [rootParts.firstObject integerValue];
    NSInteger first,count;
    while ([scan scanInteger:&first] && [scan scanInteger:&count]) {
        if (first<0 || count<0 || count>500000 || first>NSIntegerMax-count) return original;
        for (NSInteger j=0;j<count;j++) {
            NSInteger offset,gen; NSString *state=nil;
            if (![scan scanInteger:&offset] || ![scan scanInteger:&gen] || ![scan scanCharactersFromSet:[NSCharacterSet characterSetWithCharactersInString:@"fn"] intoString:&state]) return original;
            if (![state isEqual:@"n"] || offset<0 || offset>=file.length) continue;
            // A tagged reading order can omit an entire displayed equation but include its number.
            // In the private analysis view, the original page drawing then provides the actual text order.
            if (orphanedEquation && first+j==catalogNumber) {
                NSString *probe = [pdf substringWithRange:NSMakeRange(offset,MIN(4096,file.length-offset))];
                NSRange end = [probe rangeOfString:@"endobj"];
                if (end.location != NSNotFound) {
                    NSString *catalog = [probe substringToIndex:NSMaxRange(end)];
                    NSRegularExpression *tag = RE(@"/StructTreeRoot\\s+\\d+\\s+\\d+\\s+R\\b");
                    if ([catalog containsString:@"/Type/Catalog"] && ![catalog containsString:@"stream"] &&
                        [tag numberOfMatchesInString:catalog options:0 range:NSMakeRange(0,catalog.length)] == 1) {
                        NSString *geometric = [tag stringByReplacingMatchesInString:catalog options:0
                                              range:NSMakeRange(0,catalog.length) withTemplate:@""];
                        [sections appendFormat:@"%ld 1\n%010lu %05ld n \n",(long)(first+j),(unsigned long)output.length,(long)gen];
                        [output appendData:[geometric dataUsingEncoding:NSISOLatin1StringEncoding]];
                        Add(output,@"\n");
                    }
                }
            }
            NSString *prefix=[pdf substringWithRange:NSMakeRange(offset,MIN(320,file.length-offset))];
            NSTextCheckingResult *h=[header firstMatchInString:prefix options:0 range:NSMakeRange(0,prefix.length)];
            if (!h || Group(prefix,h,1).integerValue!=first+j || Group(prefix,h,2).integerValue!=gen) continue;
            NSString *dict=Group(prefix,h,3);
            NSString *extras = [RE(@"/Length\\s*\\d+|/Filter\\s*/FlateDecode|\\s+") stringByReplacingMatchesInString:dict options:0
                                       range:NSMakeRange(0,dict.length) withTemplate:@""];
            if (extras.length || ![dict containsString:@"/FlateDecode"]) continue;
            NSTextCheckingResult *l=[RE(@"/Length\\s+(\\d+)(?![0-9]|\\s+\\d+\\s+R)") firstMatchInString:dict options:0 range:NSMakeRange(0,dict.length)];
            if (!l) continue;
            NSInteger n=Group(dict,l,1).integerValue;
            NSDictionary *matches=revisions[@(n)];
            NSUInteger dataStart=offset+NSMaxRange(h.range);
            if (!matches.count || n>file.length-dataStart) continue;
            for (NSData *originalStream in matches) {
                uLongf outSize=originalStream.length;
                NSMutableData *buf=[NSMutableData dataWithLength:outSize];
                if (uncompress(buf.mutableBytes,&outSize,(const Bytef *)file.bytes+dataStart,n)!=Z_OK || outSize!=originalStream.length || ![buf isEqual:originalStream]) continue;
                NSData *changed=matches[originalStream];
                [sections appendFormat:@"%ld 1\n%010lu %05ld n \n",(long)(first+j),(unsigned long)output.length,(long)gen];
                Add(output,[NSString stringWithFormat:@"%ld %ld obj\n<< /Length %lu >>\nstream\n",(long)(first+j),(long)gen,(unsigned long)changed.length]);
                [output appendData:changed]; Add(output,@"\nendstream\nendobj\n");
                break;
            }
        }
    }
    if (!sections.length) return original;
    NSUInteger revisionOffset=output.length;
    NSMutableString *additional = [NSMutableString string];
    for (NSString *pattern in @[@"/Info\\s+\\d+\\s+\\d+\\s+R", @"/ID\\s*\\[\\s*<[0-9a-fA-F]+>\\s*<[0-9a-fA-F]+>\\s*\\]"]) {
        NSTextCheckingResult *entry = [RE(pattern) firstMatchInString:trailer options:0 range:NSMakeRange(0,trailer.length)];
        if (entry) [additional appendFormat:@" %@", [trailer substringWithRange:entry.range]];
    }
    Add(output,[NSString stringWithFormat:@"xref\n%@trailer\n<< /Size %@ /Root %@%@ /Prev %ld >>\nstartxref\n%lu\n%%%%EOF\n",
                sections,Group(trailer,size,1),Group(trailer,root,1),additional,(long)start,(unsigned long)revisionOffset]);
    PDFDocument *result=[[PDFDocument alloc]initWithData:output];
    return result.pageCount==original.pageCount ? result:original;
}

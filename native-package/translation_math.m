#import "translation_math.h"

NSString * const PDPDFFormulaMarker = @"[[PAPERDESK_PDF_FORMULA]]";

@interface PDTranslationMathProtection ()
@property (nonatomic, copy, readwrite) NSString *text;
@property (nonatomic, copy, readwrite) NSArray<NSDictionary<NSString *, NSString *> *> *pieces;
@property (nonatomic, copy) NSString *prefix;
@end

@implementation PDTranslationMathProtection
@end

static NSRegularExpression *Regex(NSString *pattern) {
    return [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
}

static NSDictionary<NSString *, NSRegularExpression *> *Patterns(void) {
    static NSDictionary *patterns;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *spaces = @"[ \\t ]*";
        NSString *formulaLetter = @"[\\p{Greek}\\x{1D400}-\\x{1D7FF}ℂℍℕℙℚℝℤℓℏ]";
        NSString *index = @"(?:[_^](?:\\{[^{}\\r\\n]{1,32}\\}|[\\p{L}0-9+−-]{1,4})(?![\\p{Latin}0-9])|[¹²³\\x{2070}-\\x{209F}ᵢⱼᵣᵤᵥᵦᵧᵨᵩᵪ′″‴']+)";
        NSString *functions = @"(?:arcsin|arccos|arctan|argmax|argmin|sqrt|sinh|cosh|tanh|sin|cos|tan|exp|log|ln|min|max|lim|det|tr|Var|Cov|Pr)";
        NSString *group = @"(?:\\([^()\\r\\n]{1,45}\\)|\\[[^\\[\\]\\r\\n]{1,45}\\]|\\|[A-Za-z0-9α-ω±+−= ]{1,35}\\|)";
        NSString *identifier = [NSString stringWithFormat:@"(?:%@|[A-Z]{1,5}(?![A-Za-z])|[a-z](?![A-Za-z0-9])|%@{1,4})(?:%@){0,3}(?:%@%@)?", functions, formulaLetter, index, spaces, group];
        NSString *number = @"(?:[0-9]+(?:[.,][0-9]+)?(?:[eE][+−-]?[0-9]+)?|\\.[0-9]+)%?";
        NSString *damage = @"(?:[\\x{FFFD}\\p{Co}]+|\\(?cid:[ \\t]*[0-9]+\\)?)";
        NSString *command = @"\\\\[A-Za-z]+(?:\\{[^{}\\r\\n]{0,64}\\}){0,3}";
        NSString *atom = [NSString stringWithFormat:@"(?:%@|%@|%@|%@|%@)", identifier, number, damage, command, group];
        NSString *product = [NSString stringWithFormat:@"(?:[+−±∑∏∫√∂∇-]%@)?%@(?:%@(?:[b-hj-zA-Z](?![A-Za-z0-9])(?:%@){0,3}|%@(?:%@){0,3})){0,3}", spaces, atom, spaces, index, formulaLetter, index];
        NSString *operand = [NSString stringWithFormat:@"(?:[+−-]?(?:[0-9]+(?:\\.[0-9]+)?)?[a-z]{2,3}(?![A-Za-z0-9])(?:%@){0,3}|%@)", index, product];
        NSString *operation = @"(?:<=|>=|!=|==|:=|->|[=<>≤≥≠≈≡≪≫∈∉∋∌⊂⊃⊆⊇∼∝±×÷⋅·∗∧∨∩∪→⇒↦+−*/-]|\\\\(?:leq|geq|neq|approx|sim|times|cdot|in|notin|subseteq|pm|to)\\b)";
        NSString *left = @"(?<![\\p{Latin}0-9_$])";
        NSString *right = @"(?![\\p{Latin}0-9_$])";
        NSString *inlineMath = [NSString stringWithFormat:@"%@%@(?>%@%@%@%@){1,32}%@", left, product, spaces, operation, spaces, operand, right];
        NSString *decorated = [NSString stringWithFormat:@"(?<![\\p{Latin}\\p{Greek}0-9_$])(?:[A-Za-z](?:%@){1,3}|%@{1,3}(?:%@){0,3}|[∑∏∫√∂∇∞∀∃ℓℏ])(?![\\p{Latin}\\p{Greek}0-9_$])", index, formulaLetter, index];
        patterns = @{
            @"explicit": Regex(@"(?s)\\\\begin[ \\t]*\\{(equation\\*?|align\\*?|alignat\\*?|flalign\\*?|gather\\*?|multline\\*?|split|eqnarray\\*?|aligned|alignedat|displaymath|math|cases|array|[pbBvV]matrix)\\}(.*?)\\\\end[ \\t]*\\{\\1\\}|\\\\\\([\\s\\S]+?\\\\\\)|\\\\\\[[\\s\\S]+?\\\\\\]"),
            @"dollars": Regex(@"\\$+"),
            @"citation": Regex(@"\\[[ \\t]*[0-9]{1,5}[ \\t]*(?:[,;，、\\-–—−][ \\t]*[0-9]{1,5}[ \\t]*)*\\]"),
            @"link": Regex(@"(?i)(?:\\bhttps?://|\\b10\\.[0-9]{4,9}/)(?:[^\\s<>\\[\\]{}()\"“”]|\\([^\\s()<>]+\\))+(?<![.,;:!?…])"),
            @"sectionNumber": Regex(@"(?m)^[ \\t]*(?:[0-9]{1,2}(?:\\.[0-9]{1,2}){1,4}\\.?|(?:[0-9]{1,2}|[IVXLCDM]{1,5})[.)]|H[1-9][0-9]{0,2}[a-z]?[.)：:])[ \\t]+(?=\\p{Lu}|\\p{Han})"),
            @"mathSignal": Regex(@"[=<>≤≥≠≈≡≪≫∈∉∋∌⊂⊃⊆⊇∼∝±×÷⋅∗∑∏∫√∂∇∞∀∃∧∨→⇒↦^_+−*/]|[¹²³\\x{2070}-\\x{209F}ᵢⱼᵣᵤᵥᵦᵧᵨᵩᵪ]|\\\\[A-Za-z]+"),
            @"latinWord": Regex(@"[A-Za-z]{2,}"),
            @"lineAlphabet": Regex(@"^[A-Za-z0-9\\p{Greek}\\p{M}\\p{Co}\\x{FFFD}\\x{1D400}-\\x{1D7FF}ℂℍℕℙℚℝℤℓℏ\\s\\p{Sm}¹²³\\x{2070}-\\x{209F}ᵢⱼᵣᵤᵥᵦᵧᵨᵩᵪ′″‴'`.,;:%!?|&<>+−*/=_^()\\[\\]{}\\\\-]+$"),
            @"standalone": Regex([NSString stringWithFormat:@"^(?:%@|%@|%@|[A-Za-z](?:%@){0,3}|%@{1,3})$", number, damage, command, index, formulaLetter]),
            @"identifier": Regex(inlineMath),
            @"decoration": Regex(decorated),
            @"damagedExpression": Regex([NSString stringWithFormat:@"%@%@%@%@%@%@(?>%@%@%@%@){0,9}%@", left, atom, spaces, damage, spaces, atom, spaces, operation, spaces, atom, right]),
            @"damage": Regex(damage),
            @"printedMathGlyph": Regex(@"[\\p{Greek}\\x{1D400}-\\x{1D7FF}₀-₉]"),
            @"operator": Regex(@"[+=−∑×÷]"),
            @"encodedOperator": Regex(@"[¼þðÞ]"),
            @"proseWord": Regex(@"(?i)\\b(?:the|where|and|which|used|effect|as|in|of|shows|this|measures|coefficient|significant|respectively|we|is)\\b"),
            @"formulaCommand": Regex(@"\\\\(?:frac|dfrac|tfrac|sqrt|overline|underline|mathbf|mathbb|boldsymbol|sum|prod|int|lim|alpha|beta|gamma|delta|epsilon|varepsilon|theta|lambda|mu|nu|xi|pi|rho|sigma|tau|phi|varphi|chi|psi|omega)(?![a-zA-Z])(?:\\{[^{}\\r\\n]{0,64}\\}){0,3}"),
            @"marker": Regex(@"\\[\\[PAPERDESK_PDF_FORMULA\\]\\]"),
        };
    });
    return patterns;
}

static BOOL Has(NSString *pattern, NSString *text) {
    return [Patterns()[pattern] firstMatchInString:text options:0 range:NSMakeRange(0, text.length)] != nil;
}

static NSString *Trim(NSString *text) {
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static BOOL FormulaVocabulary(NSString *text) {
    static NSSet *mathWords;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mathWords = [NSSet setWithArray:@[@"abs", @"arccos", @"arcsin", @"arctan", @"argmax", @"argmin", @"cos", @"cosh",
                   @"cov", @"det", @"exp", @"frac", @"infty", @"int", @"lim", @"ln", @"log", @"max", @"min", @"prod", @"sin",
                   @"sinh", @"sqrt", @"sum", @"tan", @"tanh", @"tr", @"var", @"cid", @"pr"]];
    });
    for (NSTextCheckingResult *match in [Patterns()[@"latinWord"] matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
        NSString *word = [text substringWithRange:match.range];
        if ([mathWords containsObject:word.lowercaseString] || (word.length <= 5 && [word isEqualToString:word.uppercaseString])) continue;
        return NO;
    }
    return YES;
}

static BOOL LooksLikeEquation(NSString *text) {
    if (text.length <= 360 && !Has(@"proseWord",text) && Has(@"lineAlphabet",text) &&
        [Patterns()[@"printedMathGlyph"] numberOfMatchesInString:text options:0 range:NSMakeRange(0,text.length)] >= 2 &&
        [Patterns()[@"operator"] numberOfMatchesInString:text options:0 range:NSMakeRange(0,text.length)] >= 2) return YES;
    return text.length <= 1200 && Has(@"lineAlphabet", text) &&
        (Has(@"mathSignal", text) || Has(@"damage", text)) && FormulaVocabulary(text);
}

static void Add(NSMutableArray<NSValue *> *ranges, NSMutableIndexSet *occupied, NSRange candidate) {
    if (!candidate.length || [occupied intersectsIndexesInRange:candidate]) return;
    [ranges addObject:[NSValue valueWithRange:candidate]];
    [occupied addIndexesInRange:candidate];
}

static void AddMatches(NSString *pattern, NSString *source, NSMutableArray<NSValue *> *ranges, NSMutableIndexSet *occupied) {
    [Patterns()[pattern] enumerateMatchesInString:source options:0 range:NSMakeRange(0, source.length)
                                      usingBlock:^(NSTextCheckingResult *match, NSMatchingFlags flags, BOOL *stop) {
        if (match) Add(ranges, occupied, match.range);
    }];
}

static BOOL IsEscaped(NSString *source, NSUInteger index) {
    NSUInteger preceding = index;
    while (preceding && [source characterAtIndex:preceding - 1] == '\\') preceding--;
    return (index - preceding) % 2 != 0;
}

static void AddDollarMath(NSString *source, NSMutableArray<NSValue *> *ranges, NSMutableIndexSet *occupied) {
    NSMutableArray<NSValue *> *dollars = [NSMutableArray array];
    [Patterns()[@"dollars"] enumerateMatchesInString:source options:0 range:NSMakeRange(0, source.length)
                                       usingBlock:^(NSTextCheckingResult *match, NSMatchingFlags flags, BOOL *stop) {
        if (match.range.length <= 2 && !IsEscaped(source, match.range.location) && ![occupied intersectsIndexesInRange:match.range]) {
            [dollars addObject:[NSValue valueWithRange:match.range]];
        }
    }];
    for (NSUInteger i = 0; i + 1 < dollars.count; i++) {
        NSRange opening = dollars[i].rangeValue;
        NSUInteger close = i + 1;
        if (opening.length == 2) while (close < dollars.count && dollars[close].rangeValue.length != 2) close++;
        if (close == dollars.count) break;
        NSRange closing = dollars[close].rangeValue;
        if (opening.length != closing.length || NSMaxRange(opening) == closing.location) continue;
        NSRange inside = NSMakeRange(NSMaxRange(opening), closing.location - NSMaxRange(opening));
        NSString *text = Trim([source substringWithRange:inside]);
        if (!text.length) continue;
        if (opening.length == 1) {
            if ([text rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound ||
                (NSMaxRange(closing) < source.length && [NSCharacterSet.decimalDigitCharacterSet characterIsMember:[source characterAtIndex:NSMaxRange(closing)]])) continue;
            if (!Has(@"standalone", text) && !LooksLikeEquation(text) && ![text hasPrefix:@"\\"]) continue;
        }
        Add(ranges, occupied, NSMakeRange(opening.location, NSMaxRange(closing) - opening.location));
        i = close;
    }
}

NSArray<NSValue *> *PDTranslationMathRanges(NSString *source) {
    if (!source.length) return @[];
    NSRange whole=NSMakeRange(0,source.length);
    if (source.length <= 600 && [source containsString:@"\n"] && Has(@"damage",source) &&
        !Has(@"proseWord",source) &&
        [Patterns()[@"encodedOperator"] numberOfMatchesInString:source options:0 range:whole]>=3)
        return @[[NSValue valueWithRange:whole]];
    NSMutableArray<NSValue *> *ranges = [NSMutableArray array];
    NSMutableIndexSet *occupied = [NSMutableIndexSet indexSet];
    AddMatches(@"marker", source, ranges, occupied);
    AddMatches(@"explicit", source, ranges, occupied);
    AddDollarMath(source, ranges, occupied);
    [source enumerateSubstringsInRange:NSMakeRange(0, source.length) options:NSStringEnumerationByLines
                            usingBlock:^(NSString *line, NSRange lineRange, NSRange enclosingRange, BOOL *stop) {
        NSString *trimmed = Trim(line);
        if (!LooksLikeEquation(trimmed)) return;
        NSRange inner = [line rangeOfString:trimmed];
        Add(ranges, occupied, NSMakeRange(lineRange.location + inner.location, inner.length));
    }];
    AddMatches(@"link", source, ranges, occupied);
    AddMatches(@"citation", source, ranges, occupied);
    AddMatches(@"sectionNumber", source, ranges, occupied);
    AddMatches(@"identifier", source, ranges, occupied);
    AddMatches(@"damagedExpression", source, ranges, occupied);
    AddMatches(@"formulaCommand", source, ranges, occupied);
    AddMatches(@"decoration", source, ranges, occupied);
    return [ranges sortedArrayUsingComparator:^NSComparisonResult(NSValue *left, NSValue *right) {
        NSUInteger a = left.rangeValue.location, b = right.rangeValue.location;
        return a < b ? NSOrderedAscending : a > b ? NSOrderedDescending : NSOrderedSame;
    }];
}

static PDTranslationMathProtection *ProtectionForRanges(NSString *source, NSArray<NSValue *> *ranges) {
    PDTranslationMathProtection *protection = [PDTranslationMathProtection new];
    protection.text = source;
    protection.pieces = @[];
    NSString *prefix = @"[[PD_MATH_";
    for (NSUInteger nonce = 1; [source containsString:prefix]; nonce++) {
        prefix = [NSString stringWithFormat:@"[[PD_MATH_X%lu_", (unsigned long)nonce];
    }
    protection.prefix = prefix;
    if (!ranges.count) return protection;

    NSMutableString *text = [NSMutableString string];
    NSMutableArray<NSDictionary *> *pieces = [NSMutableArray arrayWithCapacity:ranges.count];
    NSUInteger cursor = 0;
    for (NSValue *value in ranges) {
        NSRange span = value.rangeValue;
        NSString *token = [prefix stringByAppendingFormat:@"%lu]]", (unsigned long)pieces.count + 1];
        NSString *original = [source substringWithRange:span];
        BOOL damaged = Has(@"damage", original);
        // Some math fonts encode both the comparison sign before a bound and the unit
        // inside it as replacement glyphs. Keep the whole expression on the PDF.
        while (damaged && span.location > cursor && [source characterAtIndex:span.location - 1] == 0xfffd) {
            span.location--;
            span.length++;
        }
        [pieces addObject:@{@"token": token, @"original": damaged ? PDPDFFormulaMarker : original}];
        [text appendString:[source substringWithRange:NSMakeRange(cursor, span.location - cursor)]];
        [text appendString:token];
        cursor = NSMaxRange(span);
    }
    [text appendString:[source substringFromIndex:cursor]];
    protection.text = text;
    protection.pieces = pieces;
    return protection;
}

static NSString *InvalidMath(NSError **error) {
    if (error) *error = [NSError errorWithDomain:@"local.paperdesk.worker" code:1 userInfo:@{
        NSLocalizedDescriptionKey: @"翻译模型未完整保留公式或引用标记。此段译文未保存，请继续翻译以重试。"
    }];
    return nil;
}

PDTranslationMathProtection *PDProtectTranslationMath(NSString *source) {
    return ProtectionForRanges(source,PDTranslationMathRanges(source));
}

PDTranslationMathProtection *PDProtectMeasurements(NSString *source) {
    NSMutableArray<NSValue *> *ranges = [PDTranslationMathRanges(source) mutableCopy];
    NSMutableIndexSet *occupied = [NSMutableIndexSet indexSet];
    for (NSValue *value in ranges) [occupied addIndexesInRange:value.rangeValue];
    NSRegularExpression *decimal = Regex(@"[+−-]?(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]*)\\.[0-9]+(?:%|‰)?");
    for (NSTextCheckingResult *match in [decimal matchesInString:source options:0 range:NSMakeRange(0,source.length)])
        Add(ranges,occupied,match.range);
    [ranges sortUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
        return [@(a.rangeValue.location) compare:@(b.rangeValue.location)];
    }];
    return ProtectionForRanges(source,ranges);
}

NSString *PDRestoreTranslationMath(NSString *result, PDTranslationMathProtection *protection, NSError **error) {
    if (!protection.pieces.count) return result;
    NSMutableString *restored = [NSMutableString string];
    NSUInteger cursor = 0;
    for (NSDictionary *piece in protection.pieces) {
        NSString *token = piece[@"token"];
        NSRange next = [result rangeOfString:protection.prefix options:NSLiteralSearch range:NSMakeRange(cursor, result.length - cursor)];
        if (next.location == NSNotFound || token.length > result.length - next.location ||
            [result compare:token options:NSLiteralSearch range:NSMakeRange(next.location, token.length)] != NSOrderedSame) {
            return InvalidMath(error);
        }
        [restored appendString:[result substringWithRange:NSMakeRange(cursor, next.location - cursor)]];
        [restored appendString:piece[@"original"]];
        cursor = next.location + token.length;
    }
    NSString *tail = [result substringFromIndex:cursor];
    if ([tail containsString:protection.prefix]) return InvalidMath(error);
    [restored appendString:tail];
    return restored;
}

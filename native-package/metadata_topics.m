#import "metadata_topics.h"

static NSRegularExpression *Pattern(NSString *pattern) {
    return [NSRegularExpression regularExpressionWithPattern:pattern
        options:NSRegularExpressionCaseInsensitive error:NULL];
}

static NSString *Normalized(NSString *text) {
    text = [(text ?: @"") precomposedStringWithCompatibilityMapping];
    text = [text stringByReplacingOccurrencesOfString:@"\u00AD" withString:@""];
    return [text stringByReplacingOccurrencesOfString:@"[\\s\\p{Pd}]+"
        withString:@" " options:NSRegularExpressionSearch range:NSMakeRange(0, text.length)];
}

// Affiliations, contact addresses, journal titles and bibliographies are not topic evidence.
static NSString *Section(NSString *page, NSString *heading, NSString *end, NSUInteger maximum) {
    NSRange start = [Pattern(heading) rangeOfFirstMatchInString:page options:0 range:NSMakeRange(0, page.length)];
    if (start.location == NSNotFound) return @"";
    NSUInteger location = NSMaxRange(start);
    NSRange range = NSMakeRange(location, MIN(maximum, page.length - location));
    NSRange stop = [Pattern(end) rangeOfFirstMatchInString:page options:0 range:range];
    if (stop.location != NSNotFound) range.length = stop.location - location;
    return Normalized([page substringWithRange:range]);
}

static NSArray<NSArray *> *Rules(NSArray<NSArray<NSString *> *> *terms) {
    NSMutableArray *rules = [NSMutableArray arrayWithCapacity:terms.count];
    for (NSArray *term in terms) [rules addObject:@[term[0], Pattern(term[1])]];
    return rules;
}

static NSArray<NSArray *> *SubjectRules(void) {
    static NSArray *rules;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rules = Rules(@[
            @[@"极端高温", @"\\b(extreme heat|heat waves?|heatwaves?|extreme high temperatures?|extreme hot days?)\\b|极端高温|热浪|高温冲击"],
            @[@"环境投资", @"\\b(environmental|green|low carbon) (capital (allocation|expenditure|spending|investment)|investments?)\\b|环境(?:资本配置|资本支出|投资)|环保投资|绿色投资"],
            @[@"投资退出", @"\\b(investment (discontinuation|exits?|cessation|withdrawals?)|discontinu(?:ing|ation of|ed) (?:environmental |capital )?investment|divestments?)\\b|投资(?:中止|中断|退出|终止)|撤资"],
            @[@"政府补贴", @"\\b(government|public|state|federal) subsid(?:y|ies|ization|isation)\\b|政府补贴|财政补贴"],
            @[@"环境信息披露", @"\\b(environmental|carbon|climate|esg|sustainability) (?:information |risk )?(disclosures?|reporting)\\b|(?:环境|碳|气候|ESG|可持续性?)(?:信息)?披露"],
            @[@"温室气体排放", @"\\b(greenhouse gas(?:es)?|ghg|carbon(?: dioxide)?|co2) emissions?\\b|温室气体排放|碳排放|二氧化碳排放"],
            @[@"绿色创新", @"\\b(green|eco|environmental|clean technolog(?:y|ies)) (innovations?|patent(?:s|ing)?|inventions?)\\b|(?:绿色|生态|环境)(?:技术)?创新|绿色专利"],
            @[@"气候风险", @"\\b(climate (?:change |related )?risks?|physical climate risks?)\\b|气候风险|气候变化风险"],
            @[@"资本成本", @"\\b(cost of (capital|debt|equity)|financing costs?)\\b|资本成本|权益成本|债务成本|融资成本"],
            @[@"公司治理", @"\\b(corporate governance|board independence|ownership structure)\\b|公司治理|董事会独立性|股权结构"],
            @[@"机构持股", @"\\binstitutional (ownership|shareholdings?|investors?)\\b|机构持股|机构投资者"],
            @[@"诉讼风险", @"\\blitigation risks?\\b|诉讼风险"],
            @[@"企业漂绿", @"\\bgreen ?washing\\b|漂绿|洗绿"],
            @[@"气候机遇", @"\\bclimate (?:change |related )?opportunit(?:y|ies)\\b|气候机遇|气候机会"],
            @[@"金融工具", @"\\b(financial instruments?|equity instruments?|financial derivatives?)\\b|金融工具|权益工具|金融衍生品"],
            @[@"会计准则", @"\\b(ifrs|ias|gaap|accounting standards?)\\b|(?:财务报告|会计)准则"],
        ]);
    });
    return rules;
}

static NSArray<NSArray *> *DomainRules(void) {
    static NSArray *rules;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rules = Rules(@[
            @[@"经济与金融", @"\\b(economics?|finance|financial|accounting|monetary|fiscal|inflation|asset pricing|banking|macroeconomic\\w*|investments?)\\b|金融|货币政策|经济增长|宏观经济|投资|财务会计"],
            @[@"统计与计量", @"\\b(econometric\\w*|regressions?|causal inference|estimators?|bayesian|difference in differences)\\b|计量经济|回归分析|因果推断|统计推断"],
            @[@"计算机与人工智能", @"\\b(machine learning|deep learning|neural networks?|(?:large )?language models?|computer vision|artificial intelligence|algorithms?)\\b|人工智能|大语言模型|机器学习|神经网络"],
            @[@"医学与健康", @"\\b(clinical|patients?|diagnos\\w*|epidemiolog\\w*|public health|mortality)\\b|临床|公共卫生|流行病学|患者"],
            @[@"教育与社会", @"\\b(education\\w*|students?|sociolog\\w*|social policy|teachers?)\\b|教育|社会学|教师"],
            @[@"环境与能源", @"\\b(climate|environmental|renewables?|energy transition|ecolog\\w*|sustainability|biodiversity|air pollution)\\b|气候|环境保护|可再生能源|能源转型|生态|生物多样性|空气污染"],
        ]);
    });
    return rules;
}

static NSArray<NSString *> *RankedTopics(NSArray *rules, NSString *title, NSString *keywords, NSString *abstract, BOOL explicitOnly) {
    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    for (NSArray *rule in rules) {
        NSRegularExpression *expression = rule[1];
        NSRange titleHit = [expression rangeOfFirstMatchInString:title options:0 range:NSMakeRange(0, title.length)];
        NSRange keywordHit = [expression rangeOfFirstMatchInString:keywords options:0 range:NSMakeRange(0, keywords.length)];
        NSUInteger mentions = explicitOnly ? 0 : [expression numberOfMatchesInString:abstract options:0 range:NSMakeRange(0, abstract.length)];
        BOOL inTitle = titleHit.location != NSNotFound;
        BOOL inKeywords = keywordHit.location != NSNotFound;
        if (!inTitle && !inKeywords && mentions < 2) continue;
        // The heading order is useful when multiple equally prominent subjects occur in one paper.
        NSUInteger rank = inTitle ? 3 : inKeywords ? 2 : 1;
        NSUInteger position = inTitle ? titleHit.location : inKeywords ? keywordHit.location : NSNotFound;
        [candidates addObject:@{@"name":rule[0], @"rank":@(rank), @"position":@(position), @"mentions":@(mentions)}];
    }
    [candidates sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"rank" ascending:NO],
                                       [NSSortDescriptor sortDescriptorWithKey:@"position" ascending:YES],
                                       [NSSortDescriptor sortDescriptorWithKey:@"mentions" ascending:NO]]];
    NSMutableArray *labels = [NSMutableArray array];
    for (NSDictionary *candidate in candidates) {
        if (labels.count == 3) break;
        [labels addObject:candidate[@"name"]];
    }
    return labels;
}

NSArray<NSString *> *PDTopicsForPaper(NSString *title, NSString *firstPage) {
    NSString *page = firstPage ?: @"";
    NSString *abstractHeading = @"(?im)^\\h*(?:abstract\\b|摘\\h*要)\\h*[:：.–—-]?\\h*";
    NSString *keywordHeading = @"(?im)^\\h*(?:key\\h*words?\\b|index terms\\b|关\\h*键\\h*[词字])\\h*[:：.–—-]?\\h*";
    NSString *boundary = @"(?im)^\\h*(?:(?:\\d+(?:\\.\\d+)*[.)、]?|[一二三四五六七八九十]+[、.])\\h*)?(?:introduction\\b|article (?:info|history)\\b|paper type\\b|references\\b|bibliography\\b|contact\\b|correspondence\\b|copyright\\b|©|引言|绪论|前言|参考文献|JEL\\b)";
    NSString *abstract = Section(page, abstractHeading, [NSString stringWithFormat:@"(?:%@)|(?:%@)", keywordHeading, boundary], 4500);
    NSString *keywords = Section(page, keywordHeading, boundary, 600);
    NSString *name = Normalized(title);
    for (NSNumber *explicitOnly in @[@YES, @NO]) {
        for (NSArray *rules in @[SubjectRules(), DomainRules()]) {
            NSArray *labels = RankedTopics(rules, name, keywords, abstract, explicitOnly.boolValue);
            if (labels.count) return labels;
        }
    }
    return @[@"未分类"];
}

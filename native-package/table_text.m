#import "table_text.h"

static NSRegularExpression *Expression(NSString *pattern, NSRegularExpressionOptions options) {
    return [NSRegularExpression regularExpressionWithPattern:pattern options:options error:NULL];
}

static BOOL Matches(NSRegularExpression *rx, NSString *s) {
    return [rx firstMatchInString:s options:0 range:NSMakeRange(0,s.length)] != nil;
}

NSString *PDLocalTableCellText(NSString *source, NSString *regionJSON) {
    if (!source.length || source.length > 96 || !regionJSON.length) return nil;
    id region = [NSJSONSerialization JSONObjectWithData:[regionJSON dataUsingEncoding:NSUTF8StringEncoding]
                                               options:0 error:NULL];
    if (![region isKindOfClass:NSDictionary.class] || ![region[@"role"] isEqual:@"table_cell"]) return nil;
    if ([region[@"table_symbol"] isEqual:@YES] &&
        [source rangeOfString:@"^[A-Za-z][A-Za-z0-9_]*$" options:NSRegularExpressionSearch].location != NSNotFound)
        return source;
    static NSDictionary *labels, *modelLabels;
    static NSSet *codes;
    static NSRegularExpression *code, *modelHeading, *modelContext;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        labels = @{@"yes":@"是", @"no":@"否", @"none":@"无", @"min":@"最小值", @"min.":@"最小值",
                   @"minimum":@"最小值", @"max":@"最大值", @"max.":@"最大值", @"maximum":@"最大值",
                   @"mean":@"均值", @"median":@"中位数", @"sd":@"标准差", @"std. dev.":@"标准差",
                   @"standard deviation":@"标准差", @"std. error":@"标准误", @"standard error":@"标准误",
                   @"observations":@"观测数", @"variable":@"变量", @"variables":@"变量",
                   @"coefficient":@"系数", @"coefficients":@"系数", @"constant":@"常数项",
                   @"percentile":@"百分位数", @"definition":@"定义", @"definitions":@"定义",
                   @"fixed effects":@"固定效应", @"firm fixed effects":@"企业固定效应",
                   @"year fixed effects":@"年份固定效应", @"industry fixed effects":@"行业固定效应",
                   @"dependent variable":@"因变量", @"dependent variables":@"因变量",
                   @"control variables":@"控制变量", @"confidence interval":@"置信区间",
                   @"clustered standard errors":@"聚类标准误", @"clustered se":@"聚类标准误",
                   @"r-squared":@"R²", @"adjusted r2":@"调整后 R²", @"adj r2":@"调整后 R²",
                   @"overall r2":@"总体 R²", @"within r2":@"组内 R²",
                   @"financial-outcome r2":@"财务结果模型 R²", @"exit-model r2":@"退出模型 R²",
                   @"wild p":@"野生自助法p值"};
        // The same standalone nouns occur in conference programmes and geography tables.
        // Use the statistical sense only when the table caption or its headings establish it.
        modelLabels = @{@"moderator":@"调节变量", @"moderators":@"调节变量",
                        @"additional moderators":@"其他调节变量", @"reference group":@"参照组",
                        @"differential group":@"差异组", @"city clusters":@"城市聚类数",
                        @"province clusters":@"省级聚类数", @"firm clusters":@"企业聚类数",
                        @"firm controls":@"企业控制变量", @"baseline controls":@"基准控制变量",
                        @"specification":@"模型设定"};
        modelContext = Expression(@"\\b(?:regressions?|regressors?|coefficients?|covariates?|estimators?|"
                                  "robustness|sensitivity checks?|fixed effects?|variable definitions?|"
                                  "dependent variables?|confidence intervals?|standard errors?)\\b|"
                                  "(?:\\b(?:panel [a-z]|variables?)\\b.*\\(1\\))", NSRegularExpressionCaseInsensitive);
        codes = [NSSet setWithArray:@[@"Lev", @"Indep", @"Escore", @"Interestcov", @"ESGdis", @"ESGper"]];
        // Digits, embedded underscores and changes of case commonly identify variables. A normal
        // initial capital alone is insufficient (e.g. Country, Nigeria, Manufacturing).
        modelHeading = Expression(@"^(DV|IV)\\s*=\\s*([A-Za-z][A-Za-z0-9_]{0,45})$", 0);
        code = Expression(@"^(?:[A-Za-z]|[A-Z]{2,10}s?|[A-Za-z][A-Za-z0-9]*(?:_[A-Za-z0-9]+)+|[A-Za-z]+[0-9]+|[A-Za-z]+[a-z][A-Z][A-Za-z0-9]*|[A-Z]{2,}[a-z]{1,3})$", 0);
    });
    NSString *text = [source stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSTextCheckingResult *heading = [modelHeading firstMatchInString:text options:0 range:NSMakeRange(0,text.length)];
    if (heading) {
        NSString *label = [[text substringWithRange:[heading rangeAtIndex:1]] isEqual:@"DV"] ? @"因变量" : @"自变量";
        return [NSString stringWithFormat:@"%@ = %@",label,[text substringWithRange:[heading rangeAtIndex:2]]];
    }
    NSString *key = [text.lowercaseString precomposedStringWithCompatibilityMapping];
    NSString *label = labels[key];
    if (label) return label;
    NSString *modelLabel = modelLabels[key];
    NSString *context = region[@"table_context"];
    if (modelLabel && [context isKindOfClass:NSString.class] && Matches(modelContext,context)) return modelLabel;
    return ([codes containsObject:text] || Matches(code,text)) ? text : nil;
}

BOOL PDTranslationAskedForInput(NSString *source, NSString *output) {
    if (!output.length) return NO;
    static NSRegularExpression *request, *aboutTranslation;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        request = Expression(@"^(?:(?:好的|明白了?|您好|你好|抱歉|对不起|很抱歉|当然可以|hi|hello|sorry|of course)[！!，,。.:：\\s]*){0,2}"
                              "(?:[您你](?:[只仅](?:发|提)|(?:所)?提供的文本只|的消息似乎|想让我翻译|要求我把|尚未|还未|似乎|没有|未(?:附|提|发)|所提供)|"
                              "请(?:您|你)?(?:先|将|把|再)?(?:提供|发送|粘贴|上传|给出|把|将)|"
                              "(?:我|目前)(?:暂时|暂)?(?:没有|无法|未收到|需要[您你]提供|看不到|没看到)|"
                              "鉴于[您你].{0,8}(?:未|没有)|(?:未|没有)(?:收到|提供可翻译)|"
                              "please (?:provide|send|paste)|(?:you|it) (?:have only|haven.t|only sent|appears you)|"
                              "i (?:cannot|can't|didn't receive|don.t see)|there (?:is|was) no)", NSRegularExpressionCaseInsensitive);
        aboutTranslation = Expression(@"(?:翻译|译为|译成).{0,22}(?:文本|内容|原文|文字)|(?:文本|原文|内容|文字).{0,32}(?:翻译|译成|译为)|"
                                       "(?:没有|未提供|未附上).{0,8}(?:原文|文本)|(?:text|passage|source).{0,40}translat|translat.{0,40}(?:text|passage)", NSRegularExpressionCaseInsensitive);
    });
    NSString *answer = [output stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return Matches(request,answer) && Matches(aboutTranslation,answer) &&
           !(Matches(request,source) && Matches(aboutTranslation,source));
}

// Compare measurements outside protected formulas and citations. Decimal normalization treats
// .010 and 0.01 as equal while still detecting an omitted coefficient or percentage.
static NSSet<NSDecimalNumber *> *Measurements(NSString *text) {
    static NSRegularExpression *markers, *numbers, *grouping;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        markers = Expression(@"\\[\\[PD_(?:MATH|REGION)_[^\\]\\r\\n]+\\]\\]",0);
        numbers = Expression(@"(?<![a-zA-Z0-9.])(?:[0-9]{0,14}\\.[0-9]{1,14})(?![0-9]|\\.[0-9])",0);
        grouping = Expression(@"(?<=[0-9])[,，](?=[0-9]{3}(?:[,，.]|[^0-9]|$))",0);
    });
    text = [text precomposedStringWithCompatibilityMapping];
    text = [markers stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0,text.length) withTemplate:@" "];
    text = [grouping stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0,text.length) withTemplate:@""];
    NSMutableSet *result = [NSMutableSet set];
    for (NSTextCheckingResult *item in [numbers matchesInString:text options:0 range:NSMakeRange(0,text.length)]) {
        [result addObject:[NSDecimalNumber decimalNumberWithString:[text substringWithRange:item.range] locale:@{NSLocaleDecimalSeparator:@"."}]];
    }
    return result;
}

BOOL PDTranslationLostDetail(NSString *input, NSString *output) {
    // Some providers copy the metadata message onto its own first line before translating.
    // Only reject our two-field context envelope, never a JSON example present in the article.
    if ([output hasPrefix:@"{"] && ![input hasPrefix:@"{"]) {
        NSRange line = [output rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet];
        NSString *prefix = line.location == NSNotFound ? output : [output substringToIndex:line.location];
        if (prefix.length <= 2600 && [prefix containsString:@"\"paper\""] && [prefix containsString:@"\"table\""]) {
            id envelope = [NSJSONSerialization JSONObjectWithData:[prefix dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
            if ([envelope isKindOfClass:NSDictionary.class] && [envelope count] == 2 &&
                [envelope[@"paper"] isKindOfClass:NSString.class] && [envelope[@"table"] isKindOfClass:NSString.class]) return YES;
        }
    }
    if (input.length < 50 && [input rangeOfString:@"\n"].location == NSNotFound &&
        (output.length > MAX(45,input.length*3) || (output.length>30 && [output containsString:@"\n\n"]))) return YES;
    return ![Measurements(input) isSubsetOfSet:Measurements(output)];
}

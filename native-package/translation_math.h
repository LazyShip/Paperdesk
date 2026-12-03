#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString * const PDPDFFormulaMarker;

@interface PDTranslationMathProtection : NSObject
@property (nonatomic, copy, readonly) NSString *text;
@property (nonatomic, copy, readonly) NSArray<NSDictionary<NSString *, NSString *> *> *pieces;
@end

// Ascending, non-overlapping UTF-16 source ranges; suitable for keeping spans together during chunking.
NSArray<NSValue *> *PDTranslationMathRanges(NSString *source);
PDTranslationMathProtection *PDProtectTranslationMath(NSString *source);
PDTranslationMathProtection *PDProtectMeasurements(NSString *source);
NSString * _Nullable PDRestoreTranslationMath(NSString *result, PDTranslationMathProtection *protection,
                                               NSError * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END

#import <PDFKit/PDFKit.h>

NS_ASSUME_NONNULL_BEGIN
NSArray<NSDictionary *> *PDLayoutRegions(PDFPage *page, BOOL firstPage, NSString *titleHint);
void PDRemoveRepeatedLayoutMargins(NSMutableArray<NSArray<NSDictionary *> *> *pages);
NS_ASSUME_NONNULL_END

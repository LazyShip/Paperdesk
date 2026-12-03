#import <PDFKit/PDFKit.h>

NS_ASSUME_NONNULL_BEGIN
NSArray<NSDictionary *> *PDLayoutTables(PDFPage *page);
NSArray<NSValue *> *PDPDFTableRules(CGPDFPageRef page, NSRect crop);
NS_ASSUME_NONNULL_END

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The result retains the input page indexes, including pages with no body text.
NSArray<NSString *> *PDTranslationBodyPages(NSArray<NSString *> *pages, NSString *title, NSString *author);

NS_ASSUME_NONNULL_END

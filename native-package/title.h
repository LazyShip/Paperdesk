#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

NSString *PDIdentifyTitle(NSDictionary *extraction, NSString *fallback);

NSString *PDCleanChineseTitle(NSString *text);
BOOL PDTitleAlreadyChinese(NSString *title);
NSString *PDCachedChineseTitle(NSString *title, NSString *source, NSString *translation);

NS_ASSUME_NONNULL_END

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Creates a working copy from either a legacy single configuration or saved profiles.
NSMutableDictionary *PDNormalizeTranslationProfiles(NSDictionary *config);

// Pass the working copy to these accessors and operations.
NSArray<NSDictionary *> *PDTranslationProfiles(NSDictionary *config);
NSString *PDActiveTranslationProfileID(NSDictionary *config);
NSDictionary * _Nullable PDTranslationProfile(NSDictionary *config, NSString *profileID);
NSMutableDictionary *PDNewTranslationProfile(NSString *name);
BOOL PDUpsertTranslationProfile(NSMutableDictionary *config, NSDictionary *profile);
BOOL PDActivateTranslationProfile(NSMutableDictionary *config, NSString *profileID);
BOOL PDRemoveTranslationProfile(NSMutableDictionary *config, NSString *profileID);

NS_ASSUME_NONNULL_END

#import "profiles.h"

static NSString * const ProfilesKey = @"profiles";
static NSString * const ActiveProfileKey = @"active_profile";
static NSString * const DefaultProfileID = @"default";

static NSString *ProfileString(id value, NSString *fallback) {
    return [value isKindOfClass:NSString.class] ? value : fallback;
}

static NSString *ProfileLabel(id value, NSString *fallback) {
    NSString *label = [ProfileString(value, @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return label.length ? label : fallback;
}

static NSDictionary *ProfileExtra(id value) {
    if ([value isKindOfClass:NSDictionary.class]) return [value copy];
    return @{};
}

static NSString *ProfileNameForURL(NSString *base) {
    NSString *host = [NSURLComponents componentsWithString:base].host.lowercaseString;
    if ([host isEqualToString:@"api.deepseek.com"]) return @"DeepSeek";
    if ([host isEqualToString:@"api.openai.com"]) return @"OpenAI";
    return host.length ? host : @"默认方案";
}

static NSDictionary *NormalizedProfile(NSDictionary *profile, NSString *identifier) {
    NSMutableDictionary *result = [profile mutableCopy];
    NSString *base = ProfileString(profile[@"base_url"], @"https://api.deepseek.com");
    result[@"id"] = identifier;
    result[@"name"] = ProfileLabel(profile[@"name"], ProfileNameForURL(base));
    result[@"base_url"] = base;
    result[@"model"] = ProfileString(profile[@"model"], @"deepseek-flash");
    result[@"api_key"] = ProfileString(profile[@"api_key"], @"");
    result[@"extra_body"] = ProfileExtra(profile[@"extra_body"]);
    return [result copy];
}

NSArray<NSDictionary *> *PDTranslationProfiles(NSDictionary *config) {
    id profiles = config[ProfilesKey];
    return [profiles isKindOfClass:NSArray.class] ? profiles : @[];
}

NSString *PDActiveTranslationProfileID(NSDictionary *config) {
    return ProfileString(config[ActiveProfileKey], @"");
}

static NSUInteger ProfileIndex(NSArray<NSDictionary *> *profiles, NSString *identifier) {
    return [profiles indexOfObjectPassingTest:^BOOL(NSDictionary *profile, NSUInteger index, BOOL *stop) {
        return [profile[@"id"] isEqualToString:identifier];
    }];
}

NSDictionary *PDTranslationProfile(NSDictionary *config, NSString *profileID) {
    NSArray<NSDictionary *> *profiles = PDTranslationProfiles(config);
    NSUInteger index = ProfileIndex(profiles, profileID);
    return index == NSNotFound ? nil : profiles[index];
}

static void ProjectProfile(NSMutableDictionary *config, NSDictionary *profile) {
    config[ActiveProfileKey] = profile[@"id"];
    for (NSString *key in @[@"base_url", @"model", @"api_key", @"extra_body"]) config[key] = profile[key];
}

NSMutableDictionary *PDNormalizeTranslationProfiles(NSDictionary *config) {
    NSMutableDictionary *result = [config mutableCopy];
    NSMutableArray<NSDictionary *> *profiles = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in PDTranslationProfiles(config)) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *profile = item;
        NSString *identifier = ProfileLabel(profile[@"id"], @"");
        if (!identifier.length || [seen containsObject:identifier]) identifier = NSUUID.UUID.UUIDString;
        [seen addObject:identifier];
        [profiles addObject:NormalizedProfile(profile, identifier)];
    }

    if (!profiles.count) {
        NSMutableDictionary *legacy = [NSMutableDictionary dictionary];
        for (NSString *key in @[@"base_url", @"model", @"api_key", @"extra_body"]) legacy[key] = config[key];
        [profiles addObject:NormalizedProfile(legacy, DefaultProfileID)];
    }

    result[ProfilesKey] = [profiles copy];
    NSString *requested = ProfileLabel(config[ActiveProfileKey], @"");
    NSDictionary *active = PDTranslationProfile(result, requested) ?: profiles.firstObject;
    ProjectProfile(result, active);
    return result;
}

NSMutableDictionary *PDNewTranslationProfile(NSString *name) {
    return [@{@"id": NSUUID.UUID.UUIDString,
              @"name": ProfileLabel(name, @"新方案"),
              @"base_url": @"https://api.deepseek.com",
              @"model": @"deepseek-flash",
              @"api_key": @"",
              @"extra_body": @{ @"thinking": @{ @"type": @"disabled" } }} mutableCopy];
}

BOOL PDUpsertTranslationProfile(NSMutableDictionary *config, NSDictionary *profile) {
    NSString *identifier = ProfileLabel(profile[@"id"], @"");
    if (!identifier.length || ![NSJSONSerialization isValidJSONObject:profile]) return NO;

    NSMutableArray<NSDictionary *> *profiles = [PDTranslationProfiles(config) mutableCopy];
    NSDictionary *updated = NormalizedProfile(profile, identifier);
    NSUInteger index = ProfileIndex(profiles, identifier);
    if (index == NSNotFound) [profiles addObject:updated];
    else profiles[index] = updated;
    config[ProfilesKey] = [profiles copy];

    NSDictionary *active = PDTranslationProfile(config, PDActiveTranslationProfileID(config)) ?: updated;
    ProjectProfile(config, active);
    return YES;
}

BOOL PDActivateTranslationProfile(NSMutableDictionary *config, NSString *profileID) {
    NSDictionary *profile = PDTranslationProfile(config, profileID);
    if (!profile) return NO;
    ProjectProfile(config, profile);
    return YES;
}

BOOL PDRemoveTranslationProfile(NSMutableDictionary *config, NSString *profileID) {
    NSMutableArray<NSDictionary *> *profiles = [PDTranslationProfiles(config) mutableCopy];
    NSUInteger index = ProfileIndex(profiles, profileID);
    if (index == NSNotFound || profiles.count == 1) return NO;
    [profiles removeObjectAtIndex:index];
    config[ProfilesKey] = [profiles copy];

    NSDictionary *active = PDTranslationProfile(config, PDActiveTranslationProfileID(config));
    ProjectProfile(config, active ?: profiles[MIN(index, profiles.count - 1)]);
    return YES;
}

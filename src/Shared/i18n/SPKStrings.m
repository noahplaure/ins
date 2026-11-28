#import "SPKStrings.h"
#import "../SPKResourceBundle.h"

static NSString *const kSPKStringsTable = @"Localizable";

@implementation SPKStrings

+ (nullable NSBundle *)enBundle {
    static NSBundle *bundle = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *root = SPKResourceBundle();
        NSString *path = [root pathForResource:@"en" ofType:@"lproj"];
        bundle = path ? [NSBundle bundleWithPath:path] : nil;
    });
    return bundle;
}

+ (NSArray<NSString *> *)availableLanguages {
    return @[ @"en" ];
}

+ (NSArray<NSString *> *)supportedLanguages {
    return @[ @"en" ];
}

+ (nullable NSString *)matchAvailable:(NSString *)requested {
    if (requested.length == 0) return nil;
    NSString *lower = requested.lowercaseString;
    if ([lower isEqualToString:@"en"] || [lower hasPrefix:@"en-"] || [lower hasPrefix:@"en_"]) {
        return @"en";
    }
    return nil;
}

+ (NSString *)activeLanguage {
    return @"en";
}

+ (NSString *)localized:(NSString *)key {
    if (key.length == 0) return key;

    NSBundle *en = [self enBundle];
    if (en) {
        NSString *v = [en localizedStringForKey:key value:@" MISS" table:kSPKStringsTable];
        if (![v isEqualToString:@" MISS"]) return v;
    }
    return key;
}

+ (NSString *)localized:(NSString *)key forLanguage:(NSString *)language {
    (void)language;
    return [self localized:key];
}

@end

NSString *SPKLocalizedString(NSString *key, NSString *comment) {
    (void)comment;
    return [SPKStrings localized:key];
}

NSString *SPKLocalizedPlural(NSString *key, NSInteger count) {
    NSString *format = [SPKStrings localized:key];
    return [NSString localizedStringWithFormat:format, count];
}

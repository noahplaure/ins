#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Localized-string lookup for Sparkle.
///
/// Sparkle runs INSIDE Instagram's process, so `NSLocalizedString` (which reads
/// `[NSBundle mainBundle]` = Instagram) would never find our strings. Everything
/// here loads from Sparkle's OWN bundle instead.
FOUNDATION_EXPORT NSString *SPKLocalizedString(NSString *key, NSString *_Nullable comment);
FOUNDATION_EXPORT NSString *SPKLocalizedPlural(NSString *key, NSInteger count);

/// Shorthand for call sites. Use stable semantic keys, never English source text.
/// Example: `SPKL(@"COMMON_ACTION_CANCEL")`.
#define SPKL(key)            SPKLocalizedString((key), nil)
#define SPKLC(key, comment)  SPKLocalizedString((key), (comment))
#define SPKLP(key, count)    SPKLocalizedPlural((key), (count))

@interface SPKStrings : NSObject

+ (NSString *)localized:(NSString *)key;
+ (NSString *)localized:(NSString *)key forLanguage:(NSString *)language;
+ (NSArray<NSString *> *)availableLanguages;
+ (NSArray<NSString *> *)supportedLanguages;
+ (nullable NSString *)matchAvailable:(NSString *)requested;
+ (NSString *)activeLanguage;

@end

NS_ASSUME_NONNULL_END

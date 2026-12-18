#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

FOUNDATION_EXPORT NSNotificationName const PLProfilesDidChangeNotification;

@interface PLProfiles : NSObject

// the launcher and the game start read the profile from different threads, long after this
// instance is made, so the instance has to own both of these. as plain assign properties the
// path and the dictionary were freed with the caller's autorelease pool and a later read hit
// whatever object had reused that memory (a freed dictionary came back as an NSPathStore2,
// which is the "unrecognized selector objectForKeyedSubscript" crash at launch).
@property(nonatomic, copy) NSString *profilePath;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSString *> *> *> *profileDict;

+ (PLProfiles *)current;
+ (void)updateCurrent;

//+ (id)profile:(NSMutableDictionary *)profile resolveKey:(id)key;
+ (NSString *)resolveKeyForCurrentProfile:(id)key;

// Built-in profile icons are stored in the profile's existing "icon" value as
// "builtin:<identifier>". Custom photos are stored as PNG data URIs in the
// same value, so both survive in launcher_profiles.json without extra files.
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)builtinProfileIcons;
+ (UIImage *)builtinProfileIconImageForIdentifier:(NSString *)identifier size:(CGSize)size;
+ (void)loadIconForProfile:(NSDictionary *)profile intoImageView:(UIImageView *)imageView size:(CGSize)size;

// Playtime: accumulated seconds live in the profile itself ("playtimeSeconds"
// in launcher_profiles.json), so they travel with the profile. Tracking and
// display are on by default; the global "general.playtime" setting and the
// per-profile "playtimeEnabled" value can each turn it off. Off means not
// tracked and not displayed, existing totals are kept.
+ (BOOL)playtimeEnabledForProfile:(NSDictionary *)profile;
+ (NSString *)formattedPlaytimeForProfile:(NSDictionary *)profile;
+ (void)beginPlaytimeSessionForSelectedProfile;
+ (void)checkpointPlaytimeSession;
+ (void)endPlaytimeSession;

- (id)initWithCurrentInstance;
- (NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSString *> *> *)profiles;

// Profile names in the user's custom order (saved as "profileOrder" in
// launcher_profiles.json). Names missing from the saved order (new profiles)
// append at the end; stale names (deleted profiles) are ignored.
- (NSArray<NSString *> *)orderedProfileNames;
- (void)setProfileOrder:(NSArray<NSString *> *)names;

- (NSMutableDictionary<NSString *, NSString *> *)selectedProfile;
- (NSString *)selectedProfileName;
- (void)setSelectedProfileName:(NSString *)name;
- (void)save;

@end

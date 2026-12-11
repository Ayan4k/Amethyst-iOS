#import <Foundation/Foundation.h>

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

- (id)initWithCurrentInstance;
- (NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSString *> *> *)profiles;

- (NSMutableDictionary<NSString *, NSString *> *)selectedProfile;
- (NSString *)selectedProfileName;
- (void)setSelectedProfileName:(NSString *)name;
- (void)save;

@end

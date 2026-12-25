#import <Foundation/Foundation.h>

typedef void(^Callback)(id status, BOOL success);

@interface BaseAuthenticator : NSObject

@property(class) BaseAuthenticator *current;

@property NSMutableDictionary *authData;

+ (id)loadSavedName:(NSString *)name;
// Safe, user-facing auth error (title/message) for an NSError or a status
// object passed to an auth callback. Never includes the raw error, which can
// embed a failing URL containing a refresh/access token.
+ (NSDictionary *)safeAuthErrorInfoForStatus:(id)status;
// Redacted one-line description for internal logging: domain, code and the
// failing URL with token/code/password query values removed.
+ (NSString *)redactedAuthErrorDescription:(NSError *)error;
+ (NSDictionary *)tokenDataOfProfile:(NSString *)profile;

- (id)initWithInput:(NSString *)string;
- (id)initWithData:(NSMutableDictionary *)data;
- (void)loginWithCallback:(Callback)callback;
- (void)refreshTokenWithCallback:(Callback)callback;
- (BOOL)saveChanges;

@end

// BaseAuthenticator/LocalAuthenticator/MicrosoftAuthenticator are Swift
// now (same @objc names); this header is declaration-only for any
// remaining Objective-C caller and must NOT be added to the bridging
// header, where it would duplicate the Swift classes.

@interface LocalAuthenticator : BaseAuthenticator
@end

@interface MicrosoftAuthenticator : BaseAuthenticator

+ (void)clearTokenDataOfProfile:(NSString *)profile;

@end

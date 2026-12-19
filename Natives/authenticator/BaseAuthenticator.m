#import <Security/Security.h>
#import "BaseAuthenticator.h"
#import "../LauncherPreferences.h"
#import "../ios_uikit_bridge.h"
#import "../utils.h"

@implementation BaseAuthenticator

static BaseAuthenticator *current = nil;

+ (id)current {
    if (current == nil) {
        [self loadSavedName:getPrefObject(@"internal.selected_account")];
    }
    return current;
}

+ (NSDictionary *)tokenDataOfProfile:(NSString *)profile {
    return nil; // only microsoft accounts have token data, MicrosoftAuthenticator overrides this
}


+ (BOOL)isOfflineAuthError:(NSError *)error {
    if (![error.domain isEqualToString:NSURLErrorDomain]) {
        return NO;
    }
    switch (error.code) {
        case NSURLErrorNotConnectedToInternet: // -1009
        case NSURLErrorCannotFindHost:         // -1003, DNS
        case NSURLErrorDNSLookupFailed:        // -1006, DNS
        case NSURLErrorCannotConnectToHost:    // -1004, no route
        case NSURLErrorNetworkConnectionLost:  // -1005
        case NSURLErrorDataNotAllowed:         // -1020
        case NSURLErrorInternationalRoamingOff:
        case NSURLErrorCallIsActive:
            return YES;
        default:
            return NO;
    }
}

+ (NSDictionary *)safeAuthErrorInfoForStatus:(id)status {
    if ([status isKindOfClass:NSDictionary.class] && status[@"title"] && status[@"message"]) {
        return status;
    }
    if ([status isKindOfClass:NSString.class] && [(NSString *)status length] > 0) {
        // Already a safe, human-readable message (e.g. known XSTS errors).
        return @{@"title": localize(@"login.msa.error.refresh.title", nil), @"message": status};
    }
    NSError *error = [status isKindOfClass:NSError.class] ? status : nil;
    if ([self isOfflineAuthError:error]) {
        return @{
            @"title": localize(@"login.msa.error.offline.title", nil),
            @"message": localize(@"login.msa.error.offline.message", nil)
        };
    }
    return @{
        @"title": localize(@"login.msa.error.refresh.title", nil),
        @"message": localize(@"login.msa.error.refresh.message", nil)
    };
}

+ (NSString *)redactedAuthErrorDescription:(NSError *)error {
    if (!error) {
        return @"(no error)";
    }
    NSString *url = error.userInfo[NSURLErrorFailingURLStringErrorKey];
    if (url.length > 0) {
        NSRegularExpression *regex = [NSRegularExpression
            regularExpressionWithPattern:@"(?i)(refresh_token|access_token|id_token|code|password|client_secret|assertion|token)=[^&\\s]+"
            options:0 error:nil];
        url = [regex stringByReplacingMatchesInString:url options:0
            range:NSMakeRange(0, url.length) withTemplate:@"$1=<redacted>"];
        return [NSString stringWithFormat:@"%@ %ld %@", error.domain, (long)error.code, url];
    }
    return [NSString stringWithFormat:@"%@ %ld", error.domain, (long)error.code];
}

+ (void)setCurrent:(BaseAuthenticator *)auth {
    current = auth;
}

+ (id)loadSavedName:(NSString *)name {
    NSMutableDictionary *authData = parseJSONFromFile([NSString stringWithFormat:@"%s/accounts/%@.json", getenv("AME_HOME"), name]);
    if (authData[@"NSErrorObject"] != nil) {
        NSError *error = ((NSError *)authData[@"NSErrorObject"]);
        if (error.code != NSFileReadNoSuchFileError) {
            showDialog(localize(@"Error", nil), error.localizedDescription);
        }
        return nil;
    }

    if ([authData[@"expiresAt"] longValue] == 0) {
        return [[LocalAuthenticator alloc] initWithData:authData];
    } else { 
        return [[MicrosoftAuthenticator alloc] initWithData:authData];
    }
}

- (id)initWithData:(NSMutableDictionary *)data {
    current = self = [self init];
    self.authData = data;
    return self;
}

- (id)initWithInput:(NSString *)string {
    NSMutableDictionary *data = [[NSMutableDictionary alloc] init];
    data[@"input"] = string;
    return [self initWithData:data];
}

- (void)loginWithCallback:(Callback)callback {
}

- (void)refreshTokenWithCallback:(Callback)callback {
}

- (BOOL)saveChanges {
    NSError *error;

    [self.authData removeObjectForKey:@"input"];

    NSString *newPath = [NSString stringWithFormat:@"%s/accounts/%@.json", getenv("AME_HOME"), self.authData[@"username"]];
    if (self.authData[@"oldusername"] != nil && ![self.authData[@"username"] isEqualToString:self.authData[@"oldusername"]]) {
        NSString *oldPath = [NSString stringWithFormat:@"%s/accounts/%@.json", getenv("AME_HOME"), self.authData[@"oldusername"]];
        [NSFileManager.defaultManager moveItemAtPath:oldPath toPath:newPath error:&error];
        // handle error?
    }

    [self.authData removeObjectForKey:@"oldusername"];

    error = saveJSONToFile(self.authData, newPath);

    if (error != nil) {
        showDialog(@"Error while saving file", error.localizedDescription);
    }
    return error == nil;
}

@end

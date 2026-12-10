#import <Foundation/Foundation.h>
#import "ModpackAPI.h"

@interface CurseForgeAPI : ModpackAPI
+ (BOOL)isConfigured;
+ (NSDictionary *)searchParameters:(NSDictionary *)filters classID:(NSNumber *)classID offset:(NSUInteger)offset;
+ (NSDictionary *)versionFromFile:(NSDictionary *)file;
@end

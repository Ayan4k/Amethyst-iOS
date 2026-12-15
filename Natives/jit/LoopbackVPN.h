#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSNotificationName const LoopbackVPNStatusDidChangeNotification;

typedef NS_ENUM(NSInteger, LoopbackVPNStatus) {
    LoopbackVPNStatusUnknown = 0,
    LoopbackVPNStatusOff,
    LoopbackVPNStatusWireGuardWaiting,
    LoopbackVPNStatusWireGuardConnected,
    LoopbackVPNStatusLocalDevVPNConnected,
    LoopbackVPNStatusPortConflict,
    LoopbackVPNStatusError,
};

// Amethyst cannot create a packet tunnel itself under free signing. The
// official WireGuard app owns the tunnel; this object is only the local
// WireGuard peer that reflects loopback packets back into that tunnel.
// LocalDevVPN needs no responder and remains a supported alternative.
@interface LoopbackVPN : NSObject
@property(class, nonatomic, readonly) LoopbackVPN *shared;
@property(nonatomic, readonly) LoopbackVPNStatus status;
@property(nonatomic, readonly) BOOL responderRunning;
@property(nonatomic, readonly, nullable) NSDate *lastWireGuardHandshakeDate;
@property(nonatomic, readonly, nullable) NSString *lastErrorDescription;

// Starts (or retries) the UDP responder on 127.0.0.1:51820 and refreshes
// tunnel detection. Safe to call repeatedly and from the main thread.
- (void)start;
- (void)refreshStatus;

// Keep the process assertion only while a JIT operation is in flight. The
// responder socket itself stays open for the rest of the process lifetime so
// an attached debugger session does not lose its loopback path.
- (void)beginKeepingAliveForJIT;
- (void)endKeepingAliveForJIT;

// The file the user imports once into the official WireGuard app.
- (NSString *)wireGuardConfiguration;
- (nullable NSURL *)writeWireGuardConfigurationFile:(NSError **)error;
@end

NS_ASSUME_NONNULL_END

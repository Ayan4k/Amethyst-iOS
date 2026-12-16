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

// Synchronously stop the responder and free UDP 51820 so the JIT helper
// process can bind its own responder before it attaches a debugger to
// this process.  Attaching suspends every thread here, including the
// responder, so a responder living in this process cannot carry the
// tunnel through Prepare/Enable; the helper's copy can.  Call start
// again once the helper operation has finished.
- (void)stopForHelperHandoff;

// The helper operation finished and its responder is stopping.  Take the
// port back, retrying briefly while the helper releases it; that wait is
// our own handoff, not a conflict with another app.
- (void)resumeAfterHelperHandoff;

// Keep the process assertion only while a JIT operation is in flight.
- (void)beginKeepingAliveForJIT;
- (void)endKeepingAliveForJIT;

// The file the user imports once into the official WireGuard app.
- (NSString *)wireGuardConfiguration;
- (nullable NSURL *)writeWireGuardConfigurationFile:(NSError **)error;
@end

NS_ASSUME_NONNULL_END

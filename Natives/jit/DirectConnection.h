#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSNotificationName const DirectConnectionStatusDidChangeNotification;

typedef NS_ENUM(NSInteger, DirectConnectionStatus) {
    DirectConnectionStatusUnknown = 0,
    // lockdownd answered on this device with no VPN involved.
    DirectConnectionStatusReachable,
    // No Wi-Fi / Personal Hotspot interface, or lockdownd did not answer.
    DirectConnectionStatusUnreachable,
};

// VPN-free on-device lockdownd reachability, after zhosix/ldprobe
// (AGPL-3.0, https://github.com/zhosix/ldprobe): an IPv4-mapped IPv6
// destination on a dual-stack socket bound to lo0, sourced from a local
// interface address (en0 Wi-Fi or the Personal Hotspot bridge) that
// lockdownd's iOS 26.4+ peer check accepts. This only proves the device
// services answer directly; pairing and JIT enablement are unchanged,
// and the loopback VPN remains the fallback transport.
@interface DirectConnection : NSObject
@property(class, nonatomic, readonly) DirectConnection *shared;
@property(nonatomic, readonly) DirectConnectionStatus status;
// Interface that answered, e.g. @"en0" or @"bridge100", and its IPv4
// address (the address the JIT helper targets directly). Nil unless
// status is Reachable.
@property(nonatomic, readonly, nullable) NSString *interfaceName;
@property(nonatomic, readonly, nullable) NSString *address;
@property(nonatomic, readonly, nullable) NSString *lastErrorDescription;

// Starts an asynchronous probe if the last one is stale. Safe to call
// repeatedly and from the main thread; results arrive through
// DirectConnectionStatusDidChangeNotification.
- (void)refreshStatus;
@end

NS_ASSUME_NONNULL_END

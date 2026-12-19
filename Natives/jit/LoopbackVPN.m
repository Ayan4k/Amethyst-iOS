#import "LoopbackVPN.h"
#import "wg_loopback.h"
#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <errno.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <poll.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

NSNotificationName const LoopbackVPNStatusDidChangeNotification = @"LoopbackVPNStatusDidChange";

// These are em_proxy's keys, shared with SideStore/SideInstaller on purpose:
// the same Loopback.conf works in all of them. They are intentionally
// public and only authenticate a tunnel whose endpoint is 127.0.0.1 on
// the same device. They must never be reused for a real network VPN.
static const uint8_t kResponderPrivateKey[32] = {
    80, 143, 172, 8, 49, 36, 122, 213, 195, 171, 171, 206, 2, 39, 75, 123,
    73, 152, 136, 122, 32, 50, 29, 83, 3, 108, 224, 220, 42, 165, 196, 64
};
static const uint8_t kClientPublicKey[32] = {
    0xa3, 0x0d, 0x35, 0x74, 0x6c, 0xab, 0x81, 0x14, 0xab, 0x8e, 0x59, 0xfd, 0x6c, 0x66, 0xfa, 0x7f,
    0x1d, 0x05, 0xc1, 0x8e, 0x57, 0x29, 0x25, 0x4c, 0x4d, 0xaa, 0x0a, 0x43, 0x61, 0x83, 0x4a, 0x43
};

static int LoopbackRandomBytes(void *ctx, uint8_t *buffer, size_t length) {
    (void)ctx;
    arc4random_buf(buffer, length);
    return 0;
}

@interface LoopbackVPN ()
@property(nonatomic) LoopbackVPNStatus status;
@property(nonatomic) BOOL responderRunning;
@property(nonatomic, strong) NSDate *lastWireGuardHandshakeDate;
@property(nonatomic, copy) NSString *lastErrorDescription;
@property(nonatomic) int socketFD;
@property(nonatomic) BOOL threadRunning;
@property(nonatomic) BOOL stoppedForHandoff;
@property(nonatomic) BOOL helperOwnsResponder;
@property(nonatomic, strong) NSDate *reclaimDeadline;
@property(nonatomic) UIBackgroundTaskIdentifier backgroundTask;
@property(nonatomic) NSInteger keepAliveCount;
@property(nonatomic, strong) dispatch_queue_t queue;
@end

@implementation LoopbackVPN {
    wg_responder _responder;
    struct sockaddr_in _peerAddress;
    BOOL _hasPeerAddress;
    NSDate *_lastPacketDate;
    NSDate *_lastHandshakeAttemptDate;
    NSInteger _handshakeAttemptsInWindow;
}

+ (instancetype)shared {
    static LoopbackVPN *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [LoopbackVPN new]; });
    return manager;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _status = LoopbackVPNStatusUnknown;
        _socketFD = -1;
        _backgroundTask = UIBackgroundTaskInvalid;
        _queue = dispatch_queue_create("org.angelauramc.amethyst.loopback-vpn", DISPATCH_QUEUE_SERIAL);
        wg_responder_init(&_responder, kResponderPrivateKey, kClientPublicKey,
            LoopbackRandomBytes, NULL);
    }
    return self;
}

- (void)publishStatus:(LoopbackVPNStatus)status {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.status == status) return;
        self.status = status;
        NSLog(@"[LoopbackVPN] status=%ld", (long)status);
        [NSNotificationCenter.defaultCenter postNotificationName:LoopbackVPNStatusDidChangeNotification object:self];
    });
}

// Tunnel interfaces carry the loopback addresses themselves, which is how
// the two VPNs are told apart before any packet reaches the responder:
// WireGuard Loopback assigns 10.7.0.10, LocalDevVPN assigns 10.7.0.0 or
// 10.7.1.1.
- (LoopbackVPNStatus)interfaceStatus {
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) != 0) return LoopbackVPNStatusUnknown;
    LoopbackVPNStatus result = LoopbackVPNStatusOff;
    for (struct ifaddrs *iface = interfaces; iface; iface = iface->ifa_next) {
        if (!iface->ifa_addr || iface->ifa_addr->sa_family != AF_INET) continue;
        uint32_t address = ntohl(((struct sockaddr_in *)iface->ifa_addr)->sin_addr.s_addr);
        if (address == 0x0A07000A) { // 10.7.0.10
            result = LoopbackVPNStatusWireGuardWaiting;
            break;
        }
        if (address == 0x0A070000 || address == 0x0A070101) { // 10.7.0.0, 10.7.1.1
            result = LoopbackVPNStatusLocalDevVPNConnected;
        }
    }
    freeifaddrs(interfaces);
    return result;
}

// While the helper owns the responder the port being held is our own
// handoff, never a conflict.  The tunnel interface alone decides the
// status then: WireGuard up means the helper is carrying it.
- (LoopbackVPNStatus)helperOwnedStatus {
    LoopbackVPNStatus interface = [self interfaceStatus];
    if (interface == LoopbackVPNStatusWireGuardWaiting)
        return LoopbackVPNStatusWireGuardConnected;
    return interface;
}

- (void)refreshStatus {
    dispatch_async(self.queue, ^{
        if (self.helperOwnsResponder) {
            [self publishStatus:[self helperOwnedStatus]];
            return;
        }
        LoopbackVPNStatus interface = [self interfaceStatus];
        // The tunnel interface only carries 10.7.0.10 while WireGuard
        // is actually up, and our responder is listening, so that pair
        // already means connected. Requiring a recent handshake left
        // the indicator spinning forever when the VPN was turned on
        // before the app opened: no handshake or data arrives until
        // Prepare JIT generates traffic, which is exactly when users
        // saw it flip green.
        if (interface == LoopbackVPNStatusWireGuardWaiting && self.responderRunning) {
            [self publishStatus:LoopbackVPNStatusWireGuardConnected];
        } else if (interface == LoopbackVPNStatusLocalDevVPNConnected) {
            [self publishStatus:LoopbackVPNStatusLocalDevVPNConnected];
        } else if (!self.responderRunning && self.status == LoopbackVPNStatusPortConflict) {
            // Keep the conflict visible until a retry binds successfully;
            // the other responder may still carry the tunnel meanwhile.
            if (interface == LoopbackVPNStatusWireGuardWaiting) {
                [self publishStatus:LoopbackVPNStatusPortConflict];
            } else {
                [self publishStatus:interface];
            }
        } else {
            [self publishStatus:interface];
        }
    });
}

- (void)start {
    dispatch_async(self.queue, ^{
        if (self.helperOwnsResponder) {
            // Our helper holds 51820 for the JIT session.  Trying to
            // bind here only manufactures a false port conflict.
            [self refreshStatusLocked];
            return;
        }
        self.stoppedForHandoff = NO;
        if (self.threadRunning) {
            [self refreshStatusLocked];
            return;
        }
        int fd = socket(AF_INET, SOCK_DGRAM, 0);
        if (fd < 0) {
            self.lastErrorDescription = [NSString stringWithUTF8String:strerror(errno)];
            [self publishStatus:LoopbackVPNStatusError];
            return;
        }
        struct sockaddr_in address = {0};
        address.sin_family = AF_INET;
        address.sin_port = htons(51820);
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
            int error = errno;
            close(fd);
            if (error == EADDRINUSE &&
                self.reclaimDeadline &&
                [self.reclaimDeadline timeIntervalSinceNow] > 0) {
                // The helper is still releasing the port after our own
                // handoff.  Retry quietly instead of blaming another app.
                NSLog(@"[LoopbackVPN] reclaiming port 51820 from helper");
                [self publishStatus:[self helperOwnedStatus]];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [self start];
                });
            } else if (error == EADDRINUSE) {
                NSLog(@"[LoopbackVPN] port 51820 is held by another loopback app");
                [self publishStatus:LoopbackVPNStatusPortConflict];
            } else {
                self.lastErrorDescription = [NSString stringWithUTF8String:strerror(error)];
                [self publishStatus:LoopbackVPNStatusError];
            }
            return;
        }
        // Bursts (DDI download, RSD) overflow the default UDP buffers and
        // drop packets; SideInstaller's responder raises them the same way.
        int bufferSize = 4 << 20;
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufferSize, sizeof(bufferSize));
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufferSize, sizeof(bufferSize));
        self.socketFD = fd;
        self.reclaimDeadline = nil;
        self.responderRunning = YES;
        self.threadRunning = YES;
        self.lastErrorDescription = nil;
        NSLog(@"[LoopbackVPN] responder listening on 127.0.0.1:51820");
        [NSThread detachNewThreadSelector:@selector(responderThread) toTarget:self withObject:nil];
        [self refreshStatusLocked];
    });
}

// refreshStatus without re-dispatching onto the serial queue.
- (void)refreshStatusLocked {
    if (self.helperOwnsResponder) {
        [self publishStatus:[self helperOwnedStatus]];
        return;
    }
    LoopbackVPNStatus interface = [self interfaceStatus];
    // See refreshStatus: tunnel interface up + responder listening is
    // connected, no handshake needs to have been seen this run.
    if (interface == LoopbackVPNStatusWireGuardWaiting && self.responderRunning) {
        [self publishStatus:LoopbackVPNStatusWireGuardConnected];
    } else {
        [self publishStatus:interface];
    }
}

- (void)responderThread {
    @autoreleasepool {
        uint8_t input[2048];
        uint8_t output[2048];
        uint8_t packet[2048];
        int fd = self.socketFD;
        while (!self.stoppedForHandoff) {
            struct pollfd pfd = {.fd = fd, .events = POLLIN};
            int ready = poll(&pfd, 1, 1000);
            if (self.stoppedForHandoff) return;
            if (ready < 0 && errno != EINTR) {
                // iOS can take the socket while the app is backgrounded;
                // bind a fresh one instead of polling a dead fd forever.
                NSLog(@"[LoopbackVPN] socket failed (%s); rebinding", strerror(errno));
                dispatch_sync(self.queue, ^{
                    close(self.socketFD);
                    self.socketFD = -1;
                    self.threadRunning = NO;
                    self.responderRunning = NO;
                });
                [NSThread sleepForTimeInterval:0.2];
                [self start];
                return;
            }
            if (ready <= 0) continue;
            struct sockaddr_in source = {0};
            socklen_t sourceLength = sizeof(source);
            ssize_t received = recvfrom(fd, input, sizeof(input), 0,
                (struct sockaddr *)&source, &sourceLength);
            if (received <= 0) continue;
            // The responder only ever talks to the WireGuard app on this
            // device; anything else is not our peer.
            if (source.sin_addr.s_addr != htonl(INADDR_LOOPBACK)) continue;
            // Blocks cannot capture C arrays; alias them through pointers.
            // dispatch_sync blocks until done, so the buffers stay alive.
            uint8_t *inputPtr = input, *outputPtr = output, *packetPtr = packet;
            struct sockaddr_in *sourcePtr = &source;
            dispatch_sync(self.queue, ^{
                [self handleDatagram:inputPtr length:(size_t)received from:sourcePtr
                              output:outputPtr packet:packetPtr];
            });
        }
    }
}

- (void)handleDatagram:(uint8_t *)input length:(size_t)length
                  from:(struct sockaddr_in *)source
                output:(uint8_t *)output packet:(uint8_t *)packet {
    BOOL isHandshake = length >= 4 && input[0] == 1 && input[1] == 0 && input[2] == 0 && input[3] == 0;
    if (isHandshake) {
        // WireGuard retries every few seconds; anything faster is noise.
        NSDate *now = NSDate.date;
        if (!self->_lastHandshakeAttemptDate ||
            [now timeIntervalSinceDate:self->_lastHandshakeAttemptDate] > 60) {
            self->_lastHandshakeAttemptDate = now;
            self->_handshakeAttemptsInWindow = 0;
        }
        if (++self->_handshakeAttemptsInWindow > 30) return;
    }

    size_t outputLength = 0;
    size_t packetLength = 0;
    wg_event event = WG_EVENT_DROP;
    int result = wg_responder_process_datagram(&_responder, input, length,
        output, 2048, &outputLength, packet, 2048, &packetLength, &event);
    if (result != WG_OK) {
        NSLog(@"[LoopbackVPN] responder error %d", result);
        return;
    }
    switch (event) {
        case WG_EVENT_HANDSHAKE: {
            _peerAddress = *source;
            _hasPeerAddress = YES;
            self.lastWireGuardHandshakeDate = NSDate.date;
            // 148 bytes is our own initiation (the client held keys from
            // a previous run); 92 is our response; 32 is the keepalive
            // confirming our initiation.  "Connected" is only claimed
            // once authenticated data actually decrypts, below.
            NSLog(@"[LoopbackVPN] WireGuard handshake datagram (%zu bytes)",
                outputLength);
            if (outputLength > 0) {
                sendto(self.socketFD, output, outputLength, 0,
                    (struct sockaddr *)source, sizeof(*source));
            }
            break;
        }
        case WG_EVENT_DATA: {
            _peerAddress = *source;
            _hasPeerAddress = YES;
            self->_lastPacketDate = NSDate.date;
            self.lastWireGuardHandshakeDate = NSDate.date;
            [self publishStatus:LoopbackVPNStatusWireGuardConnected];
            if (![self reflectPacket:packet length:&packetLength]) return;
            size_t replyLength = 0;
            if (wg_responder_encrypt_packet(&_responder, packet, packetLength,
                    output, 2048, &replyLength) == WG_OK && replyLength > 0) {
                sendto(self.socketFD, output, replyLength, 0,
                    (struct sockaddr *)source, sizeof(*source));
            }
            break;
        }
        case WG_EVENT_KEEPALIVE:
            _peerAddress = *source;
            _hasPeerAddress = YES;
            self->_lastPacketDate = NSDate.date;
            self.lastWireGuardHandshakeDate = NSDate.date;
            [self publishStatus:LoopbackVPNStatusWireGuardConnected];
            break;
        default:
            break;
    }
}

// Swap source and destination so the packet is delivered back to this
// device as if it came from 10.7.0.1, like SideStore/SideInstaller
// em_proxy. The IPv4 and TCP/UDP checksums cover the same address words
// either way round, so they stay valid.
- (BOOL)reflectPacket:(uint8_t *)packet length:(size_t *)lengthPtr {
    size_t length = *lengthPtr;
    if (length < 20 || (packet[0] >> 4) != 4) return NO;
    size_t headerLength = (packet[0] & 0x0F) * 4;
    if (headerLength < 20 || headerLength > length) return NO;
    // WireGuard pads transport plaintext to a multiple of 16 bytes. The
    // decrypted buffer therefore carries zero padding after the IP packet;
    // trim to the IPv4 total length or the tunnel interface can drop the
    // reflected packet for disagreeing with its own header.
    size_t totalLength = ((size_t)packet[2] << 8) | packet[3];
    if (totalLength < headerLength || totalLength > length) return NO;
    uint32_t source = 0, destination = 0;
    memcpy(&source, packet + 12, 4);
    memcpy(&destination, packet + 16, 4);
    // Log the first packets in detail (ports and TCP flags) so a stall
    // shows whether the SYN-ACK ever came back through the tunnel.
    static NSInteger loggedPackets;
    if (loggedPackets < 60) {
        loggedPackets++;
        unsigned srcPort = 0, dstPort = 0, flags = 0;
        if ((packet[9] == 6 || packet[9] == 17) &&
            totalLength >= headerLength + 4) {
            srcPort = ((unsigned)packet[headerLength] << 8) |
                      packet[headerLength + 1];
            dstPort = ((unsigned)packet[headerLength + 2] << 8) |
                      packet[headerLength + 3];
        }
        if (packet[9] == 6 && totalLength >= headerLength + 14)
            flags = packet[headerLength + 13];
        NSLog(@"[LoopbackVPN] reflect #%ld %u.%u.%u.%u:%u -> %u.%u.%u.%u:%u proto %u flags 0x%02x %zu bytes",
            (long)loggedPackets,
            packet[12], packet[13], packet[14], packet[15], srcPort,
            packet[16], packet[17], packet[18], packet[19], dstPort,
            packet[9], flags, totalLength);
    }
    // Swap, do not rewrite: swapping keeps the IPv4 and TCP/UDP checksums
    // valid whatever the source was, exactly like em_proxy.  Rewriting to
    // fixed addresses breaks both checksums if the source was anything
    // other than 10.7.0.10, and the packet is then dropped by the stack.
    memcpy(packet + 12, &destination, 4);
    memcpy(packet + 16, &source, 4);
    *lengthPtr = totalLength;
    return YES;
}

- (void)stopForHelperHandoff {
    // Synchronous: the helper must be able to bind 51820 before it starts
    // talking to 10.7.0.1, and this process may be suspended by the
    // debugger at any point after that.
    dispatch_sync(self.queue, ^{
        self.stoppedForHandoff = YES;
        self.helperOwnsResponder = YES;
        self.reclaimDeadline = nil;
        if (self.socketFD >= 0) {
            close(self.socketFD);
            self.socketFD = -1;
        }
        self.threadRunning = NO;
        self.responderRunning = NO;
        NSLog(@"[LoopbackVPN] responder stopped for helper handoff");
    });
}

- (void)resumeAfterHelperHandoff {
    dispatch_async(self.queue, ^{
        self.helperOwnsResponder = NO;
        // The helper stops its responder as its request completes, but
        // the extension process may take a moment to let go of the
        // socket.  Give reclaiming a short grace window before the
        // port being held counts as another app's conflict.
        self.reclaimDeadline = [NSDate dateWithTimeIntervalSinceNow:15];
        NSLog(@"[LoopbackVPN] taking responder back from helper");
    });
    [self start];
}

- (void)beginKeepingAliveForJIT {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.keepAliveCount++;
        if (self.backgroundTask != UIBackgroundTaskInvalid) return;
        __weak LoopbackVPN *weakSelf = self;
        self.backgroundTask = [UIApplication.sharedApplication
            beginBackgroundTaskWithName:@"AmethystLoopbackVPN"
            expirationHandler:^{
                LoopbackVPN *manager = weakSelf;
                if (!manager) return;
                NSLog(@"[LoopbackVPN] background assertion expired");
                [UIApplication.sharedApplication endBackgroundTask:manager.backgroundTask];
                manager.backgroundTask = UIBackgroundTaskInvalid;
            }];
    });
}

- (void)endKeepingAliveForJIT {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.keepAliveCount > 0) self.keepAliveCount--;
        if (self.keepAliveCount == 0 && self.backgroundTask != UIBackgroundTaskInvalid) {
            [UIApplication.sharedApplication endBackgroundTask:self.backgroundTask];
            self.backgroundTask = UIBackgroundTaskInvalid;
        }
    });
}

- (NSString *)wireGuardConfiguration {
    // The client private key is public by design (see above); the tunnel
    // endpoint is this same device.
    // AllowedIPs must cover the whole /24, not just 10.7.0.1/32: iOS
    // derives the tunnel's included routes from it, and a reflected
    // packet is addressed to 10.7.0.10.  With a /32 the system drops
    // that packet before it reaches the local stack, so the SYN is
    // reflected but no SYN-ACK ever comes back.  em_proxy uses /24.
    return @"[Interface]\n"
        "PrivateKey = AIIeeUDvk3NeAFJ9BWCQvPJize/9WZibMnGJ/0rt5k4=\n"
        "Address = 10.7.0.10/24\n"
        "\n"
        "[Peer]\n"
        "PublicKey = kHDoekeYhBvfW9a9UQ+UCmpbG423eejTjcjW+DT+JF0=\n"
        "Endpoint = 127.0.0.1:51820\n"
        "AllowedIPs = 10.7.0.0/24\n";
}

- (NSURL *)writeWireGuardConfigurationFile:(NSError **)error {
    NSURL *file = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:@"Loopback.conf"]];
    if (![[self wireGuardConfiguration] writeToURL:file atomically:YES
            encoding:NSUTF8StringEncoding error:error]) {
        return nil;
    }
    return file;
}

@end

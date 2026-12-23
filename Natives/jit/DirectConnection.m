#import "DirectConnection.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

NSNotificationName const DirectConnectionStatusDidChangeNotification = @"DirectConnectionStatusDidChange";

// Direct lockdownd reachability without a loopback VPN, after
// zhosix/ldprobe (AGPL-3.0): connect to the device's own lockdownd
// (TCP 62078) through an IPv4-mapped IPv6 destination on a dual-stack
// socket with IPV6_BOUND_IF=lo0, sourced from a local interface
// address. The mapped destination plus lo0 binding passes the sandbox
// rule for the local lockdownd port, and the Wi-Fi / hotspot-bridge
// source address passes lockdownd's iOS 26.4+ peer check. Verified on
// device with the LDProbe diagnostic app (directReachable=true,
// wifiDirect=true, tunnels=0) before this integration.

@interface DirectConnection ()
@property(nonatomic) DirectConnectionStatus status;
@property(nonatomic, copy, nullable) NSString *interfaceName;
@property(nonatomic, copy, nullable) NSString *address;
@property(nonatomic, copy, nullable) NSString *lastErrorDescription;
@property(nonatomic) BOOL probing;
@property(nonatomic, strong, nullable) NSDate *lastProbeDate;
@end

@implementation DirectConnection

+ (instancetype)shared {
    static DirectConnection *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [DirectConnection new]; });
    return manager;
}

- (void)refreshStatus {
    @synchronized (self) {
        if (self.probing) return;
        if (self.lastProbeDate && [NSDate.date timeIntervalSinceDate:self.lastProbeDate] < 5.0) return;
        self.probing = YES;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self probe];
    });
}

- (void)publishStatus:(DirectConnectionStatus)status
        interfaceName:(NSString *)interfaceName
              address:(NSString *)address
                error:(NSString *)error {
    BOOL changed;
    @synchronized (self) {
        changed = self.status != status ||
            ![self.interfaceName isEqualToString:interfaceName] ||
            ![self.address isEqualToString:address];
        self.status = status;
        self.interfaceName = interfaceName;
        self.address = address;
        self.lastErrorDescription = error;
        self.probing = NO;
        self.lastProbeDate = NSDate.date;
    }
    NSLog(@"[Connection] direct %@%@%@",
        status == DirectConnectionStatusReachable ? @"reachable" : @"unreachable",
        interfaceName ? [NSString stringWithFormat:@" via %@ (%@)", interfaceName, address] : @"",
        error ? [NSString stringWithFormat:@": %@", error] : @"");
    if (changed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter
                postNotificationName:DirectConnectionStatusDidChangeNotification object:self];
        });
    }
}

// Local IPv4 interfaces lockdownd accepts as a peer: Wi-Fi (en0) and
// the Personal Hotspot bridge (bridge100, present even with no clients
// tethered). Cellular pdp_ip* is point-to-point and never loops back
// locally, and tunnels are the VPN path, so both are excluded.
- (NSArray<NSDictionary *> *)candidateInterfaces {
    NSMutableArray *candidates = [NSMutableArray array];
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return candidates;
    for (struct ifaddrs *entry = list; entry; entry = entry->ifa_next) {
        if (!entry->ifa_addr || entry->ifa_addr->sa_family != AF_INET) continue;
        if (!(entry->ifa_flags & IFF_UP) || !(entry->ifa_flags & IFF_RUNNING)) continue;
        if (entry->ifa_flags & (IFF_LOOPBACK | IFF_POINTOPOINT)) continue;
        NSString *name = @(entry->ifa_name);
        if (![name isEqualToString:@"en0"] && ![name hasPrefix:@"bridge"]) continue;
        char text[INET_ADDRSTRLEN] = {0};
        struct sockaddr_in *sin = (struct sockaddr_in *)entry->ifa_addr;
        if (!inet_ntop(AF_INET, &sin->sin_addr, text, sizeof(text))) continue;
        [candidates addObject:@{@"name": name, @"address": @(text)}];
    }
    freeifaddrs(list);
    // Wi-Fi first: it is the common case and the one verified on device.
    [candidates sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL aWifi = [a[@"name"] isEqualToString:@"en0"];
        BOOL bWifi = [b[@"name"] isEqualToString:@"en0"];
        return aWifi == bWifi ? NSOrderedSame : (aWifi ? NSOrderedAscending : NSOrderedDescending);
    }];
    return candidates;
}

// One mapped-socket QueryType round trip to lockdownd. QueryType is
// unauthenticated; this proves reachability only, never pairing.
- (BOOL)queryLockdowndAtAddress:(NSString *)address error:(NSString **)error {
    int fd = socket(AF_INET6, SOCK_STREAM, 0);
    if (fd < 0) {
        if (error) *error = [NSString stringWithFormat:@"socket errno=%d", errno];
        return NO;
    }
    BOOL ok = NO;
    NSString *failure = nil;
    NSMutableData *response = nil;
    NSData *body = nil;
    int off = 0;
    setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off));
    unsigned int lo0 = if_nametoindex("lo0");
    if (lo0) setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &lo0, sizeof(lo0));

    struct in_addr ipv4;
    if (inet_pton(AF_INET, address.UTF8String, &ipv4) != 1) {
        failure = @"bad candidate address";
        goto done;
    }
    // Destination is the candidate interface's own address, mapped.
    // No explicit source bind: the kernel sources from that interface,
    // so lockdownd sees a local-network peer, not loopback. This is
    // the exact shape LDProbe verified on device.
    struct sockaddr_in6 dest = {0};
    dest.sin6_len = sizeof(dest);
    dest.sin6_family = AF_INET6;
    dest.sin6_addr.s6_addr[10] = 0xff;
    dest.sin6_addr.s6_addr[11] = 0xff;
    memcpy(&dest.sin6_addr.s6_addr[12], &ipv4, sizeof(ipv4));
    dest.sin6_port = htons(62078);
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    if (connect(fd, (struct sockaddr *)&dest, sizeof(dest)) != 0 && errno != EINPROGRESS) {
        failure = [NSString stringWithFormat:@"connect errno=%d", errno];
        goto done;
    }
    struct pollfd pfd = {.fd = fd, .events = POLLOUT};
    if (poll(&pfd, 1, 2000) <= 0) {
        failure = @"connect timed out";
        goto done;
    }
    int sockError = 0;
    socklen_t errorLength = sizeof(sockError);
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockError, &errorLength);
    if (sockError != 0) {
        failure = [NSString stringWithFormat:@"connect errno=%d", sockError];
        goto done;
    }
    fcntl(fd, F_SETFL, flags);
    struct timeval timeout = {.tv_sec = 2, .tv_usec = 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    // lockdownd speaks length-prefixed plist. QueryType needs no pairing.
    static const char request[] =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
        "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
        "<plist version=\"1.0\"><dict>"
        "<key>Request</key><string>QueryType</string>"
        "</dict></plist>";
    uint32_t length = htonl((uint32_t)(sizeof(request) - 1));
    if (send(fd, &length, sizeof(length), 0) != sizeof(length) ||
        send(fd, request, sizeof(request) - 1, 0) != (ssize_t)(sizeof(request) - 1)) {
        failure = [NSString stringWithFormat:@"send errno=%d", errno];
        goto done;
    }
    // The reply is framed the same way: a 4-byte big-endian length, then
    // the plist body. Read until the whole frame has arrived, like
    // LDProbe's recvResponse does. A single recv is not enough: it may
    // return only the length prefix or part of the body. Searching the
    // raw buffer with strstr is also wrong, because the length prefix
    // starts with NUL bytes and strstr stops at the first one, so the
    // type string in the body is never seen.
    response = [NSMutableData data];
    NSUInteger targetLength = 0;
    while (targetLength == 0 || response.length < targetLength) {
        char chunk[2048];
        ssize_t received = recv(fd, chunk, sizeof(chunk), 0);
        if (received < 0) {
            if (errno == EINTR) continue;
            failure = [NSString stringWithFormat:
                @"recv errno=%d after %lu bytes", errno, (unsigned long)response.length];
            goto done;
        }
        if (received == 0) break;
        [response appendBytes:chunk length:(NSUInteger)received];
        if (targetLength == 0 && response.length >= sizeof(uint32_t)) {
            uint32_t bodyLength = 0;
            [response getBytes:&bodyLength length:sizeof(bodyLength)];
            bodyLength = ntohl(bodyLength);
            // Same cap LDProbe uses; a QueryType reply is a few hundred bytes.
            targetLength = MIN((NSUInteger)65536, sizeof(uint32_t) + (NSUInteger)bodyLength);
        }
        if (response.length >= 65536) break;
    }
    if (response.length <= sizeof(uint32_t)) {
        failure = [NSString stringWithFormat:
            @"lockdownd reply too short: %lu bytes", (unsigned long)response.length];
        goto done;
    }
    body = [response subdataWithRange:
        NSMakeRange(sizeof(uint32_t), response.length - sizeof(uint32_t))];
    ok = [body rangeOfData:[@"com.apple.mobile.lockdown" dataUsingEncoding:NSUTF8StringEncoding]
                   options:0 range:NSMakeRange(0, body.length)].location != NSNotFound;
    if (!ok) {
        // Keep the evidence in the log: how much arrived and what the
        // start of the body actually says, with non-printables dotted.
        NSUInteger previewLength = MIN(body.length, (NSUInteger)120);
        const unsigned char *bytes = body.bytes;
        NSMutableString *preview = [NSMutableString stringWithCapacity:previewLength];
        for (NSUInteger i = 0; i < previewLength; i++) {
            unsigned char c = bytes[i];
            [preview appendFormat:@"%c", (c >= 0x20 && c < 0x7f) ? c : '.'];
        }
        failure = [NSString stringWithFormat:
            @"lockdownd answered without its type: %lu bytes, body starts: %@",
            (unsigned long)response.length, preview];
    }
done:
    close(fd);
    if (!ok && error) *error = failure;
    return ok;
}

- (void)probe {
    NSArray *candidates = [self candidateInterfaces];
    if (!candidates.count) {
        [self publishStatus:DirectConnectionStatusUnreachable interfaceName:nil address:nil
            error:@"no Wi-Fi or Personal Hotspot interface"];
        return;
    }
    NSString *lastError = nil;
    for (NSDictionary *candidate in candidates) {
        NSString *error = nil;
        if ([self queryLockdowndAtAddress:candidate[@"address"] error:&error]) {
            [self publishStatus:DirectConnectionStatusReachable
                interfaceName:candidate[@"name"] address:candidate[@"address"] error:nil];
            return;
        }
        lastError = [NSString stringWithFormat:@"%@ (%@): %@",
            candidate[@"name"], candidate[@"address"], error ?: @"failed"];
    }
    [self publishStatus:DirectConnectionStatusUnreachable interfaceName:nil address:nil error:lastError];
}

@end

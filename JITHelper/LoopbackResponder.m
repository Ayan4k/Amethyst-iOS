// WireGuard loopback responder for the JIT helper process.
//
// Why here and not in the host app: Prepare/Enable attach a debugger to
// the host, which suspends every host thread.  A responder living in the
// host therefore dies mid-operation and the helper's connection to
// 10.7.0.1 resets after the tunnel has already carried traffic.  This
// helper process is not suspended when it attaches, so its responder
// keeps reflecting packets for the whole session, the same way
// SideInstaller's separate app does.  The host stops its own responder
// (freeing UDP 51820) before starting a helper operation and takes it
// back afterwards for status detection.
//
// The keys are intentionally public: they only authenticate a tunnel
// whose endpoint is 127.0.0.1 on the same device.  They must match
// LoopbackVPN.m in the host and must never be reused for a real VPN.

#import <Foundation/Foundation.h>
#import "wg_loopback.h"
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static const uint8_t kResponderPrivateKey[32] = {
    173, 199, 32, 244, 14, 142, 233, 159, 194, 136, 248, 182, 19, 79, 35, 160,
    52, 250, 142, 230, 38, 160, 255, 70, 176, 30, 2, 66, 142, 41, 70, 122
};
static const uint8_t kClientPublicKey[32] = {
    0x8e, 0xe1, 0x71, 0xef, 0x5a, 0x85, 0xc2, 0x30, 0x65, 0x63, 0x6c, 0x2a,
    0xbd, 0x99, 0x8a, 0xde, 0x7d, 0xc7, 0x8f, 0xe5, 0x56, 0x2e, 0xb1, 0x2b,
    0x39, 0xb2, 0x7b, 0x05, 0x1b, 0x9f, 0xd7, 0x6b
};

static int HelperRandomBytes(void *ctx, uint8_t *buffer, size_t length) {
    (void)ctx;
    arc4random_buf(buffer, length);
    return 0;
}

// Swap source and destination so the packet is delivered back to this
// device as if it came from 10.7.0.1, like em_proxy.  Trim WireGuard's
// 16-byte-multiple padding to the IPv4 total length first.  Swapping
// (rather than rewriting) keeps IPv4 and TCP/UDP checksums valid.
static BOOL HelperReflectPacket(uint8_t *packet, size_t *lengthPtr) {
    size_t length = *lengthPtr;
    if (length < 20 || (packet[0] >> 4) != 4) return NO;
    size_t headerLength = (packet[0] & 0x0F) * 4;
    if (headerLength < 20 || headerLength > length) return NO;
    size_t totalLength = ((size_t)packet[2] << 8) | packet[3];
    if (totalLength < headerLength || totalLength > length) return NO;
    uint32_t source = 0, destination = 0;
    memcpy(&source, packet + 12, 4);
    memcpy(&destination, packet + 16, 4);
    memcpy(packet + 12, &destination, 4);
    memcpy(packet + 16, &source, 4);
    *lengthPtr = totalLength;
    return YES;
}

// The responder must stop when the helper request completes.  The
// system keeps this extension process warm afterwards, so a responder
// thread that runs forever keeps UDP 51820 bound and the host then
// reports its own helper as another app holding the port.
static pthread_mutex_t HelperResponderLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL HelperResponderRunning = NO;
static volatile BOOL HelperResponderStop = NO;
static dispatch_semaphore_t HelperResponderExited = NULL;

static void HelperResponderThread(void) {
    @autoreleasepool {
        int fd = socket(AF_INET, SOCK_DGRAM, 0);
        if (fd < 0) {
            NSLog(@"[LoopbackVPN] helper responder socket failed (%s)", strerror(errno));
            pthread_mutex_lock(&HelperResponderLock);
            HelperResponderRunning = NO;
            dispatch_semaphore_t exited = HelperResponderExited;
            pthread_mutex_unlock(&HelperResponderLock);
            if (exited) dispatch_semaphore_signal(exited);
            return;
        }
        struct sockaddr_in address = {0};
        address.sin_family = AF_INET;
        address.sin_port = htons(51820);
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
            // Another loopback app holds the port, or LocalDevVPN is in
            // use and needs no responder.  Either way, do not fail JIT.
            NSLog(@"[LoopbackVPN] helper responder could not bind 51820 (%s); continuing",
                strerror(errno));
            close(fd);
            pthread_mutex_lock(&HelperResponderLock);
            HelperResponderRunning = NO;
            dispatch_semaphore_t exited = HelperResponderExited;
            pthread_mutex_unlock(&HelperResponderLock);
            if (exited) dispatch_semaphore_signal(exited);
            return;
        }
        int bufferSize = 4 << 20;
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufferSize, sizeof(bufferSize));
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufferSize, sizeof(bufferSize));
        NSLog(@"[LoopbackVPN] helper responder listening on 127.0.0.1:51820");

        wg_responder responder;
        wg_responder_init(&responder, kResponderPrivateKey, kClientPublicKey,
            HelperRandomBytes, NULL);
        uint8_t input[2048];
        uint8_t output[2048];
        uint8_t packet[2048];
        long reflected = 0;
        while (!HelperResponderStop) {
            struct pollfd pfd = {.fd = fd, .events = POLLIN};
            int ready = poll(&pfd, 1, 200);
            if (ready <= 0) continue;
            struct sockaddr_in source = {0};
            socklen_t sourceLength = sizeof(source);
            ssize_t received = recvfrom(fd, input, sizeof(input), 0,
                (struct sockaddr *)&source, &sourceLength);
            if (received <= 0) continue;
            if (source.sin_addr.s_addr != htonl(INADDR_LOOPBACK)) continue;
            size_t outputLength = 0;
            size_t packetLength = 0;
            wg_event event = WG_EVENT_DROP;
            int result = wg_responder_process_datagram(&responder, input,
                (size_t)received, output, sizeof(output), &outputLength,
                packet, sizeof(packet), &packetLength, &event);
            if (result != WG_OK) continue;
            if (event == WG_EVENT_HANDSHAKE) {
                NSLog(@"[LoopbackVPN] helper handshake datagram (%zu bytes)", outputLength);
                if (outputLength > 0) {
                    sendto(fd, output, outputLength, 0,
                        (struct sockaddr *)&source, sizeof(source));
                }
            } else if (event == WG_EVENT_DATA) {
                if (!HelperReflectPacket(packet, &packetLength)) continue;
                if (++reflected <= 60) {
                    NSLog(@"[LoopbackVPN] helper reflect #%ld %zu bytes", reflected, packetLength);
                }
                size_t replyLength = 0;
                if (wg_responder_encrypt_packet(&responder, packet, packetLength,
                        output, sizeof(output), &replyLength) == WG_OK && replyLength > 0) {
                    sendto(fd, output, replyLength, 0,
                        (struct sockaddr *)&source, sizeof(source));
                }
            }
        }
        close(fd);
        pthread_mutex_lock(&HelperResponderLock);
        HelperResponderRunning = NO;
        dispatch_semaphore_t exited = HelperResponderExited;
        pthread_mutex_unlock(&HelperResponderLock);
        NSLog(@"[LoopbackVPN] helper responder stopped, port 51820 released");
        if (exited) dispatch_semaphore_signal(exited);
    }
}

void AmethystStartHelperLoopbackResponder(void) {
    pthread_mutex_lock(&HelperResponderLock);
    if (HelperResponderRunning) {
        pthread_mutex_unlock(&HelperResponderLock);
        return;
    }
    HelperResponderRunning = YES;
    HelperResponderStop = NO;
    HelperResponderExited = dispatch_semaphore_create(0);
    pthread_mutex_unlock(&HelperResponderLock);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        HelperResponderThread();
    });
}

// Stop the responder and wait until the socket is closed, so the host
// can bind 51820 again for status detection.  A later request starts a
// fresh responder with AmethystStartHelperLoopbackResponder.
void AmethystStopHelperLoopbackResponder(void) {
    pthread_mutex_lock(&HelperResponderLock);
    if (!HelperResponderRunning) {
        pthread_mutex_unlock(&HelperResponderLock);
        return;
    }
    HelperResponderStop = YES;
    dispatch_semaphore_t exited = HelperResponderExited;
    pthread_mutex_unlock(&HelperResponderLock);
    if (exited) {
        dispatch_semaphore_wait(exited,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
    }
}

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
    80, 143, 172, 8, 49, 36, 122, 213, 195, 171, 171, 206, 2, 39, 75, 123,
    73, 152, 136, 122, 32, 50, 29, 83, 3, 108, 224, 220, 42, 165, 196, 64
};
static const uint8_t kClientPublicKey[32] = {
    0xa3, 0x0d, 0x35, 0x74, 0x6c, 0xab, 0x81, 0x14, 0xab, 0x8e, 0x59, 0xfd, 0x6c, 0x66, 0xfa, 0x7f,
    0x1d, 0x05, 0xc1, 0x8e, 0x57, 0x29, 0x25, 0x4c, 0x4d, 0xaa, 0x0a, 0x43, 0x61, 0x83, 0x4a, 0x43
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

// The socket is created and bound synchronously in
// AmethystStartHelperLoopbackResponder, before prepareDevice/enableJIT
// touch 10.7.0.1.  Starting it async raced the first connection: on a
// slower device the SYN entered the tunnel before anything listened on
// 51820 and Prepare timed out even though WireGuard showed Connected.
static void HelperResponderThread(int fd) {
    @autoreleasepool {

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

// Returns 0 once the responder is bound and listening, or the errno
// that prevented binding (EADDRINUSE when another loopback app holds
// the port) so the caller can fail with a clear message instead of a
// silent tunnel timeout.
int AmethystStartHelperLoopbackResponder(void) {
    pthread_mutex_lock(&HelperResponderLock);
    if (HelperResponderRunning) {
        pthread_mutex_unlock(&HelperResponderLock);
        return 0;
    }
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) {
        int error = errno;
        NSLog(@"[LoopbackVPN] helper responder socket failed (%s)", strerror(error));
        pthread_mutex_unlock(&HelperResponderLock);
        return error;
    }
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_port = htons(51820);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    // The host stops its responder before this request, but its socket
    // can take a moment to release.  Retry briefly before giving up.
    int error = 0;
    for (int attempt = 0; attempt < 20; attempt++) {
        if (bind(fd, (struct sockaddr *)&address, sizeof(address)) == 0) {
            error = 0;
            break;
        }
        error = errno;
        if (error != EADDRINUSE) break;
        usleep(100 * 1000);
    }
    if (error != 0) {
        NSLog(@"[LoopbackVPN] helper responder could not bind 51820 (%s)",
            strerror(error));
        close(fd);
        pthread_mutex_unlock(&HelperResponderLock);
        return error;
    }
    int bufferSize = 4 << 20;
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufferSize, sizeof(bufferSize));
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufferSize, sizeof(bufferSize));
    NSLog(@"[LoopbackVPN] helper responder listening on 127.0.0.1:51820");
    HelperResponderRunning = YES;
    HelperResponderStop = NO;
    HelperResponderExited = dispatch_semaphore_create(0);
    pthread_mutex_unlock(&HelperResponderLock);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        HelperResponderThread(fd);
    });
    return 0;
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

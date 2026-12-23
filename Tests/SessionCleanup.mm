#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <atomic>
#include <cstdio>
#include <sys/socket.h>
#include <unistd.h>
#import "../Bridge/Core.h"

// Runs sessions as the app does: connect on a worker thread, free the session on the main thread, then let
// the worker exit. A local responder answers each client's first packet so that it starts a TLS handshake,
// which is when OpenSSL begins keeping data for the worker thread. Run it with Guard Malloc.
static std::atomic_int handshakes{0};

static int respond() {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t length = sizeof(address);
    if (fd < 0 || bind(fd, reinterpret_cast<sockaddr *>(&address), length) ||
        getsockname(fd, reinterpret_cast<sockaddr *>(&address), &length)) return 0;
    [NSThread detachNewThreadWithBlock:^{
        unsigned char in[4096];
        for (;;) {
            sockaddr_in peer{};
            socklen_t size = sizeof(peer);
            const ssize_t n = recvfrom(fd, in, sizeof(in), 0, reinterpret_cast<sockaddr *>(&peer), &size);
            if (n < 9) continue;
            if (in[0] >> 3 == 4) handshakes++; // P_CONTROL_V1, carrying the ClientHello
            if (in[0] >> 3 != 7) continue;     // P_CONTROL_HARD_RESET_CLIENT_V2
            // Server reset: opcode, session ID, one acknowledged packet (0), the client's session ID, packet 0.
            unsigned char out[26] = {8 << 3, 1, 2, 3, 4, 5, 6, 7, 8, 1};
            memcpy(out + 14, in + 1, 8);
            sendto(fd, out, sizeof(out), 0, reinterpret_cast<sockaddr *>(&peer), size);
        }
    }];
    return ntohs(address.sin_port);
}

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    NSString *cert = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:nil];
    NSString *key = [NSString stringWithContentsOfFile:@(argv[2]) encoding:NSUTF8StringEncoding error:nil];
    const int port = respond();
    if (!cert || !key || !port) { std::puts("FAIL: session cleanup setup"); return 1; }
    NSData *profile = [[NSString stringWithFormat:
        @"client\ndev tun\nproto udp\nremote 127.0.0.1 %d\nnobind\n<ca>\n%@</ca>\n<cert>\n%@</cert>\n<key>\n%@</key>\n",
        port, cert, cert, key] dataUsingEncoding:NSUTF8StringEncoding];

    for (int i = 0; i < 2; i++) {
        const int before = handshakes;
        __block QVCore *core = [QVCore new];
        dispatch_semaphore_t ran = dispatch_semaphore_create(0), freed = dispatch_semaphore_create(0);
        NSThread *worker = [[NSThread alloc] initWithBlock:^{
            @autoreleasepool {
                [core run:profile shareDeviceInfo:NO connectIdentity:YES posture:nil
                    event:^(NSString *, NSString *, BOOL) {}
                    establish:^int(NSArray *, NSArray *, NSArray *, NSInteger) { return -1; }];
            }
            dispatch_semaphore_signal(ran);
            dispatch_semaphore_wait(freed, DISPATCH_TIME_FOREVER);
        }];
        [worker start];
        for (int wait = 0; handshakes == before && wait < 1000; wait++) usleep(10000);
        if (handshakes == before) { std::puts("FAIL: session never started a TLS handshake"); return 1; }
        [core stop];
        dispatch_semaphore_wait(ran, DISPATCH_TIME_FOREVER);
        core = nil;
        dispatch_semaphore_signal(freed);
        while (!worker.finished) usleep(1000);
        usleep(200000); // OpenSSL's cleanup runs as the thread exits, after it is marked finished.
    }
    std::puts("PASS: sessions clean up their thread before they are freed");
    return 0;
}

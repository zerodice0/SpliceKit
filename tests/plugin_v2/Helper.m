#import "../../Sources/SpliceKitPluginV2.h"
#import "../../Sources/SpliceKitPluginRegistry.h"
#import <CoreFoundation/CoreFoundation.h>
#import <errno.h>
#import <limits.h>
#import <stdlib.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <unistd.h>

// Link product-owned public-ObjC FF stand-ins into this executable when composing
// the cross-repository smoke. SDK owners and contexts still come from production.
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2) { fprintf(stderr, "usage: plugin-v2-helper <inherited-unix-stream-fd>\n"); return 64; }
        char *end = NULL; errno = 0;
        long number = strtol(argv[1], &end, 10);
        if (errno || !end || *end || number < 3 || number > INT_MAX) return 64;
        int fd = (int)number, type = 0;
        struct sockaddr_un address = {0};
        socklen_t length = sizeof(address), typeLength = sizeof(type);
        if (getsockname(fd, (struct sockaddr *)&address, &length) || address.sun_family != AF_UNIX ||
            getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &typeLength) || type != SOCK_STREAM) return 65;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                SpliceKitV2ServeClientFd(fd, ^NSDictionary *(NSDictionary *request) {
                    if ([request[@"method"] isEqual:@"debug.loadPlugin"]) {
                        fprintf(stderr, "unexpected legacy loader fallback\n"); abort();
                    }
                    BOOL handled = NO;
                    NSDictionary *value = SpliceKit_dispatchPluginRequest(request, &handled);
                    if (handled) return value;
                    return @{@"error": @{@"code": @(-32601), @"message": @"FCP builtin unavailable in headless helper"}};
                });
                SpliceKitV2CloseAllConnections();
                // Close callbacks queued by production run before stopping main.
                dispatch_async(dispatch_get_main_queue(), ^{ CFRunLoopStop(CFRunLoopGetMain()); });
            }
        });
        CFRunLoopRun();
        return 0;
    }
}

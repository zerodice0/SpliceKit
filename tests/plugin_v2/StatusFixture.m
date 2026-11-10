#import "../../Sources/SpliceKitPluginV2.h"
#import <fcntl.h>
#import <unistd.h>

static SpliceKitPluginHostV2 gHost;
static SpliceKitPluginOwnerV2 *gOwner;
static NSLock *gLock;
static unsigned gInitializations, gCloses;
static NSInteger gConstructorStatus, gInitializingStatus;

static NSInteger StatusCode(NSString *pluginId) {
    NSDictionary *value = SpliceKitV2DebugLoad(@{@"action": @"status", @"mode": @"pinnedV2", @"pluginId": pluginId});
    return [value[@"error"][@"data"][@"code"] integerValue];
}

__attribute__((constructor)) static void Construct(void) {
    @autoreleasepool {
        const char *path = getenv("SPLICEKIT_FIXTURE_LOG");
        if (path) {
            int fd = open(path, O_CREAT | O_APPEND | O_WRONLY, 0600);
            if (fd >= 0) { write(fd, "S", 1); close(fd); }
        }
        gConstructorStatus = StatusCode(@"status.one");
    }
}

BOOL SpliceKitPlugin_initV2(const SpliceKitPluginAPI *legacy, const SpliceKitPluginHostV2 *host,
                           SpliceKitPluginOwnerV2 *owner, NSError **error) {
    if (host->abiVersion != 2 || host->structSize != sizeof(*host)) return NO;
    gHost = *host; gOwner = owner; gLock = [NSLock new]; gInitializations++;
    gInitializingStatus = StatusCode(@(legacy->pluginId));
    return host->setConnectionClosedHandler(owner, ^(NSDictionary *identity) {
        [gLock lock]; gCloses++; [gLock unlock];
    }, error);
}

NSDictionary *StatusFixtureCapabilities(void) {
    return gHost.copyCapabilities(gOwner, NULL);
}
NSDictionary *StatusFixtureSnapshot(void) {
    [gLock lock];
    NSDictionary *value = @{@"constructorStatus": @(gConstructorStatus), @"initializingStatus": @(gInitializingStatus),
        @"initializations": @(gInitializations), @"closes": @(gCloses)};
    [gLock unlock]; return value;
}

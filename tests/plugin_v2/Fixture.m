#import "FixtureAPI.h"
#import "../../Sources/SpliceKit.h"
#import <dlfcn.h>
#import <fcntl.h>
#import <unistd.h>
#ifndef FIXTURE_KIND
#define FIXTURE_KIND 1
#endif
#ifndef FIXTURE_FAIL
#define FIXTURE_FAIL 0
#endif
static SpliceKitPluginHostV2 gHost;
static SpliceKitPluginOwnerV2 *gOwner;
static NSLock *gLock;
static NSMutableDictionary *gContexts;
static unsigned gInvocations, gCloses, gInitCount;
static BOOL gCloseWasLive, gCapabilitiesDuringInit;
static NSInteger gReentryCode;

__attribute__((constructor)) static void Construct(void) {
    @autoreleasepool {
        const char *logPath = getenv("SPLICEKIT_FIXTURE_LOG");
        if (logPath) {
            int fd = open(logPath, O_CREAT | O_APPEND | O_WRONLY, 0600);
            if (fd >= 0) { char byte = '0' + FIXTURE_KIND; write(fd, &byte, 1); close(fd); }
        }
        const char *path = getenv("SPLICEKIT_REENTRY_PATH");
        if (path) {
            NSError *error = nil;
            NSDictionary *result = SpliceKitPluginInstallPinnedV2(@(path), @"constructor.reentry", @"/unused", &error);
            gReentryCode = result ? -1 : error.code;
        }
    }
}

BOOL SpliceKitPlugin_initV2(const SpliceKitPluginAPI *legacy, const SpliceKitPluginHostV2 *host,
                           SpliceKitPluginOwnerV2 *owner, NSError **error) {
    gInitCount++;
    if (host->abiVersion != 2 || host->structSize != sizeof(*host)) return NO;
    gHost = *host; gOwner = owner; gLock = [NSLock new]; gContexts = [NSMutableDictionary new];
    NSError *capError = nil;
    gCapabilitiesDuringInit = host->copyCapabilities(owner, &capError) != nil;
    NSString *method = [@"fixture." stringByAppendingString:@(legacy->pluginId)];
    BOOL registered = host->registerMainRequestMethod(owner, method,
        ^NSDictionary *(NSDictionary *params, SpliceKitRequestContextV2 *context) {
            NSString *slot = params[@"slot"] ?: @"default";
            [gLock lock]; gInvocations++; gContexts[slot] = context; [gLock unlock];
            if ([params[@"throw"] boolValue]) [NSException raise:@"FixtureException" format:@"fixture"];
            NSError *identityError = nil;
            NSDictionary *identity = gHost.copyRequestIdentity(gOwner, context, &identityError);
            if (params[@"emit"]) gHost.enqueueRequestEvent(gOwner, context,
                @"fcpAgent.media.existingXMLPreparation.completed", params[@"emit"], NULL);
            return @{@"identity": identity ?: @{}, @"mainThread": @(NSThread.isMainThread), @"kind": @(FIXTURE_KIND)};
        }, @{@"readOnly": @YES}, error);
    if (!registered) return NO;
    BOOL closed = host->setConnectionClosedHandler(owner, ^(NSDictionary *identity) {
        [gLock lock]; NSArray *contexts = [gContexts.allValues copy]; [gLock unlock];
        BOOL live = NO;
        for (SpliceKitRequestContextV2 *context in contexts) {
            NSDictionary *current = gHost.copyRequestIdentity(gOwner, context, NULL);
            if ([current[@"connectionId"] isEqual:identity[@"connectionId"]]) live = YES;
        }
        [gLock lock]; gCloses++; gCloseWasLive |= live; [gLock unlock];
    }, error);
    return closed && !FIXTURE_FAIL;
}

void FixtureRegisterLegacyMethod(NSString *name) {
    SpliceKit_registerPluginMethod(name, ^NSDictionary *(NSDictionary *params) {
        return @{@"kind": @(FIXTURE_KIND)};
    }, @{@"source": @"native fixture"});
}

NSDictionary *FixtureSnapshot(void) {
    [gLock lock]; NSDictionary *result = @{@"invocations": @(gInvocations), @"closes": @(gCloses),
        @"closeWasLive": @(gCloseWasLive), @"initCount": @(gInitCount),
        @"capabilitiesDuringInit": @(gCapabilitiesDuringInit), @"constructorReentryCode": @(gReentryCode)};
    [gLock unlock]; return result;
}
NSDictionary *FixtureIdentity(NSString *slot, NSError **error) {
    [gLock lock]; SpliceKitRequestContextV2 *context = gContexts[slot]; [gLock unlock];
    return gHost.copyRequestIdentity(gOwner, context, error);
}
SpliceKitEventEnqueueResultV2 FixtureEmit(NSString *slot, NSDictionary *payload, NSError **error) {
    [gLock lock]; SpliceKitRequestContextV2 *context = gContexts[slot]; [gLock unlock];
    return gHost.enqueueRequestEvent(gOwner, context, @"fcpAgent.media.existingXMLPreparation.completed", payload, error);
}

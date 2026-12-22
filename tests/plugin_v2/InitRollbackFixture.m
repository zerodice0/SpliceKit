#import "../../Sources/SpliceKitPluginV2.h"
#include <pthread.h>

#ifndef ROLLBACK_KIND
#define ROLLBACK_KIND 0
#endif
static SpliceKitPluginAPI gAPI;
static SpliceKitPluginHostV2 gHost;
static SpliceKitPluginOwnerV2 *gOwner;
static NSThread *gEntryThread;
static BOOL gForeignThread;
static NSUInteger gSeedCalls, gOutsideCalls, gProbeCalls;

static NSString *AttemptName(NSString *suffix) {
    return [NSString stringWithFormat:@"rollback.%@.%@", ROLLBACK_KIND == 1 ? @"no" : @"throw", suffix];
}

static SpliceKitMethodHandler Calculation(NSInteger base) {
    return [^NSDictionary *(NSDictionary *params) {
        return @{@"value": @(base + [params[@"delta"] integerValue]), @"foreignThread": @(gForeignThread)};
    } copy];
}

static void *ForeignMutations(void *unused) {
    @autoreleasepool {
        gForeignThread = NSThread.currentThread != gEntryThread;
        gAPI.registerMethod(AttemptName(@"race"), Calculation(200 + ROLLBACK_KIND), @{@"origin": @"foreign"});
        gAPI.unregisterMethod(AttemptName(@"deleted"));
        SpliceKitV2SetLegacyMethod(AttemptName(@"reservation-only"), ^{});
        gAPI.registerMethod(AttemptName(@"foreign"), Calculation(300 + ROLLBACK_KIND), @{@"origin": @"foreign"});
    }
    return NULL;
}

BOOL SpliceKitPlugin_initV2(const SpliceKitPluginAPI *legacy,
                           const SpliceKitPluginHostV2 *host,
                           SpliceKitPluginOwnerV2 *owner, NSError **error) {
    gAPI = *legacy; gHost = *host; gOwner = owner;
#if ROLLBACK_KIND == 0
    legacy->registerMethod(@"rollback.preexisting", ^NSDictionary *(NSDictionary *params) {
        return @{@"value": @(31 + [params[@"delta"] integerValue]), @"calls": @(++gSeedCalls)};
    }, @{@"origin": @"seed"});
    legacy->registerMethod(@"rollback.removeExisting", Calculation(73), @{@"origin": @"seed-remove"});
    legacy->registerMethod(@"rollback.seed.installOutside", ^NSDictionary *(NSDictionary *params) {
        NSString *name = [@"rollback.outside." stringByAppendingString:params[@"stage"]];
        NSUInteger ordinal = ++gOutsideCalls;
        gAPI.registerMethod(name, Calculation(500 + ordinal), @{@"origin": @"outside-entry"});
        return @{@"ordinal": @(ordinal)};
    }, @{@"readOnly": @NO});
    return YES;
#elif ROLLBACK_KIND == 1 || ROLLBACK_KIND == 2
    gEntryThread = NSThread.currentThread;
    legacy->registerMethod(AttemptName(@"new"), Calculation(100), @{@"origin": @"failed-entry"});
    legacy->registerMethod(@"rollback.preexisting", Calculation(101), @{@"origin": @"attempt-first"});
    legacy->unregisterMethod(@"rollback.preexisting");
    legacy->registerMethod(@"rollback.preexisting", Calculation(102), nil);
    legacy->unregisterMethod(@"rollback.removeExisting");
    if (ROLLBACK_KIND == 2)
        legacy->registerMethod(@"rollback.outside.after-no", Calculation(103), @{@"origin": @"attempt-overwrite"});
    legacy->registerMethod(AttemptName(@"race"), Calculation(104), @{@"origin": @"attempt-first"});
    legacy->registerMethod(AttemptName(@"deleted"), Calculation(105), @{@"origin": @"attempt-first"});
    legacy->registerMethod(AttemptName(@"reservation-only"), Calculation(106), @{@"origin": @"attempt-first"});
    pthread_t thread;
    if (pthread_create(&thread, NULL, ForeignMutations, NULL) || pthread_join(thread, NULL)) return NO;
    legacy->registerMethod(AttemptName(@"race"), Calculation(400), @{@"origin": @"attempt-last"});
    legacy->registerMethod(AttemptName(@"deleted"), Calculation(401), @{@"origin": @"attempt-last"});
    if (ROLLBACK_KIND == 2) [NSException raise:@"RollbackFixtureFailure" format:@"after real legacy mutations"];
    return NO;
#else
    for (NSString *name in @[@"rollback.no.new", @"rollback.throw.new"]) {
        if (!host->registerMainRequestMethod(owner, name,
            ^NSDictionary *(NSDictionary *params, SpliceKitRequestContextV2 *context) {
                NSDictionary *identity = gHost.copyRequestIdentity(gOwner, context, NULL);
                return @{@"value": @(7 + [params[@"value"] integerValue] * 11), @"identity": identity};
            }, @{@"readOnly": @YES}, error)) return NO;
        legacy->registerMethod(name, Calculation(999), @{});
        legacy->unregisterMethod(name);
    }
    NSArray *reserved = @[@"rollback.preexisting", @"rollback.no.race", @"rollback.throw.race",
        @"rollback.no.deleted", @"rollback.throw.deleted", @"rollback.no.reservation-only",
        @"rollback.throw.reservation-only", @"rollback.outside.after-no", @"rollback.outside.after-throw"];
    for (NSString *name in reserved) {
        NSError *conflict = nil;
        if (host->registerMainRequestMethod(owner, name,
            ^NSDictionary *(NSDictionary *params, SpliceKitRequestContextV2 *context) {
                return @{@"invalid-replacement": @YES};
            }, @{}, &conflict) || conflict.code != SpliceKitPluginMethodConflictV2) return NO;
    }
    legacy->registerMethod(@"rollback.probe.general", ^NSDictionary *(NSDictionary *params) {
        return @{@"value": @([params[@"value"] integerValue] * 5), @"calls": @(++gProbeCalls)};
    }, @{@"readOnly": @NO});
    return YES;
#endif
}

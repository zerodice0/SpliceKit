//
//  SpliceKitAudioBusDiagnostics.m
//  Installs and configures live audio-bus probes and records scoping window events.
//

#import "SpliceKitAudioBusDiagnosticsInternal.h"

static IMP sOriginalAddScopingWindow = NULL;
static IMP sOriginalEnumerateScopingWindows = NULL;
static BOOL sAudioBusDiagnosticsInstalled = NO;
static BOOL sAudioBusDiagnosticsEnabled = NO;
BOOL sAudioBusDiagnosticsIncludeStacks = NO;
BOOL sAudioBusDiagnosticsStoreHandles = NO;
static NSUInteger sAudioBusDiagnosticsMaxEvents = 200;
static NSUInteger sAudioBusDiagnosticsSequence = 0;
static NSMutableArray<NSDictionary *> *sAudioBusDiagnosticsEvents = nil;

static NSObject *SpliceKitAudioBusDiagnosticsLock(void) {
    static NSObject *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [NSObject new];
        sAudioBusDiagnosticsEvents = [NSMutableArray array];
    });
    return lock;
}

static void SpliceKitAudioBusRecordScopingWindow(id list, void *window, NSString *kind) {
    if (!sAudioBusDiagnosticsEnabled || !window) return;

    @autoreleasepool {
        NSDictionary *windowDescription = SpliceKitAudioBusDescribeScopingWindow(window);
        NSMutableDictionary *event = windowDescription
            ? [windowDescription mutableCopy]
            : [NSMutableDictionary dictionary];
        event[@"kind"] = kind ?: @"scopingWindow";
        event[@"windowListPointer"] = SpliceKitAudioBusPointerString((__bridge const void *)list);
        event[@"timestamp"] = @([[NSDate date] timeIntervalSince1970]);
        event[@"thread"] = [NSThread currentThread].name.length > 0
            ? [NSThread currentThread].name
            : ([NSThread isMainThread] ? @"main" : @"background");

        @synchronized (SpliceKitAudioBusDiagnosticsLock()) {
            sAudioBusDiagnosticsSequence += 1;
            event[@"sequence"] = @(sAudioBusDiagnosticsSequence);
            [sAudioBusDiagnosticsEvents addObject:event];
            while (sAudioBusDiagnosticsEvents.count > sAudioBusDiagnosticsMaxEvents) {
                [sAudioBusDiagnosticsEvents removeObjectAtIndex:0];
            }
        }
    }
}

static void SpliceKitAudioBusDiagnostics_addScopingWindow(id self, SEL _cmd, void *window) {
    if (sOriginalAddScopingWindow) {
        ((void (*)(id, SEL, void *))sOriginalAddScopingWindow)(self, _cmd, window);
    }
    SpliceKitAudioBusRecordScopingWindow(self, window, @"addScopingWindow");
}

static void SpliceKitAudioBusDiagnostics_enumerateScopingWindows(id self, SEL _cmd, id block) {
    if (!sOriginalEnumerateScopingWindows) return;
    if (!block) {
        ((void (*)(id, SEL, id))sOriginalEnumerateScopingWindows)(self, _cmd, block);
        return;
    }

    void (^wrappedBlock)(void *, BOOL *) = ^(void *window, BOOL *stop) {
        SpliceKitAudioBusRecordScopingWindow(self, window, @"enumerateScopingWindows");
        ((void (^)(void *, BOOL *))block)(window, stop);
    };
    ((void (*)(id, SEL, id))sOriginalEnumerateScopingWindows)(self, _cmd, wrappedBlock);
}

static BOOL SpliceKitAudioBusDiagnosticsInstall(void) {
    @synchronized (SpliceKitAudioBusDiagnosticsLock()) {
        if (sAudioBusDiagnosticsInstalled) return YES;
    }

    Class cls = NSClassFromString(@"FFAudioDynamicScopingWindowList");
    SEL addSelector = NSSelectorFromString(@"addScopingWindow:");
    SEL enumerateSelector = NSSelectorFromString(@"enumerateScopingWindowsUsingBlock:");
    if (!cls || !class_getInstanceMethod(cls, addSelector)) {
        SpliceKit_log(@"[AudioBusDiagnostics] FFAudioDynamicScopingWindowList.addScopingWindow: not found");
        return NO;
    }
    if (!class_getInstanceMethod(cls, enumerateSelector)) {
        SpliceKit_log(@"[AudioBusDiagnostics] FFAudioDynamicScopingWindowList.enumerateScopingWindowsUsingBlock: not found");
        return NO;
    }

    IMP originalAdd = SpliceKit_swizzleMethod(cls, addSelector, (IMP)SpliceKitAudioBusDiagnostics_addScopingWindow);
    IMP originalEnumerate = SpliceKit_swizzleMethod(cls, enumerateSelector, (IMP)SpliceKitAudioBusDiagnostics_enumerateScopingWindows);
    if (!originalAdd || !originalEnumerate) {
        if (originalAdd) SpliceKit_unswizzleMethod(cls, addSelector);
        if (originalEnumerate) SpliceKit_unswizzleMethod(cls, enumerateSelector);
        return NO;
    }

    @synchronized (SpliceKitAudioBusDiagnosticsLock()) {
        sOriginalAddScopingWindow = originalAdd;
        sOriginalEnumerateScopingWindows = originalEnumerate;
        sAudioBusDiagnosticsInstalled = YES;
    }

    SpliceKit_log(@"[AudioBusDiagnostics] Installed scoping window probes");
    return YES;
}

NSDictionary *SpliceKit_handleAudioBusDiagnostics(NSString *method, NSDictionary *params) {
    NSString *action = nil;
    if ([method hasPrefix:@"audioBusDiagnostics."]) {
        action = [method substringFromIndex:[@"audioBusDiagnostics." length]];
    }
    if (action.length == 0 && [params[@"action"] isKindOfClass:[NSString class]]) {
        action = params[@"action"];
    }
    if (action.length == 0) action = @"state";

    if ([action isEqualToString:@"install"]) {
        BOOL installed = SpliceKitAudioBusDiagnosticsInstall();
        return @{@"installed": @(installed)};
    }

    if ([action isEqualToString:@"start"]) {
        BOOL installed = SpliceKitAudioBusDiagnosticsInstall();
        if (!installed) return @{@"error": @"Could not install audio bus diagnostics"};

        NSNumber *maxEvents = [params[@"maxEvents"] isKindOfClass:[NSNumber class]] ? params[@"maxEvents"] : nil;
        NSNumber *includeStacks = [params[@"includeStacks"] isKindOfClass:[NSNumber class]] ? params[@"includeStacks"] : nil;
        NSNumber *storeHandles = [params[@"storeHandles"] isKindOfClass:[NSNumber class]] ? params[@"storeHandles"] : nil;

        @synchronized (SpliceKitAudioBusDiagnosticsLock()) {
            [sAudioBusDiagnosticsEvents removeAllObjects];
            sAudioBusDiagnosticsMaxEvents = maxEvents ? MAX((NSUInteger)1, [maxEvents unsignedIntegerValue]) : 200;
            sAudioBusDiagnosticsIncludeStacks = includeStacks ? [includeStacks boolValue] : NO;
            sAudioBusDiagnosticsStoreHandles = storeHandles ? [storeHandles boolValue] : NO;
            sAudioBusDiagnosticsEnabled = YES;
        }

        SpliceKit_log(@"[AudioBusDiagnostics] Started maxEvents=%lu includeStacks=%@ storeHandles=%@",
                      (unsigned long)sAudioBusDiagnosticsMaxEvents,
                      sAudioBusDiagnosticsIncludeStacks ? @"yes" : @"no",
                      sAudioBusDiagnosticsStoreHandles ? @"yes" : @"no");
        return @{@"status": @"started",
                 @"installed": @YES,
                 @"maxEvents": @(sAudioBusDiagnosticsMaxEvents),
                 @"includeStacks": @(sAudioBusDiagnosticsIncludeStacks),
                 @"storeHandles": @(sAudioBusDiagnosticsStoreHandles)};
    }

    if ([action isEqualToString:@"stop"]) {
        @synchronized (SpliceKitAudioBusDiagnosticsLock()) {
            sAudioBusDiagnosticsEnabled = NO;
        }
        return @{@"status": @"stopped"};
    }

    if ([action isEqualToString:@"clear"]) {
        @synchronized (SpliceKitAudioBusDiagnosticsLock()) {
            [sAudioBusDiagnosticsEvents removeAllObjects];
        }
        return @{@"status": @"cleared"};
    }

    if ([action isEqualToString:@"state"]) {
        @synchronized (SpliceKitAudioBusDiagnosticsLock()) {
            return @{@"installed": @(sAudioBusDiagnosticsInstalled),
                     @"enabled": @(sAudioBusDiagnosticsEnabled),
                     @"includeStacks": @(sAudioBusDiagnosticsIncludeStacks),
                     @"storeHandles": @(sAudioBusDiagnosticsStoreHandles),
                     @"maxEvents": @(sAudioBusDiagnosticsMaxEvents),
                     @"eventCount": @(sAudioBusDiagnosticsEvents.count),
                     @"events": [sAudioBusDiagnosticsEvents copy]};
        }
    }

    if ([action isEqualToString:@"mediatorState"]) {
        return SpliceKitAudioBusMediatorState(params ?: @{});
    }

    return @{@"error": [NSString stringWithFormat:@"Unknown audio bus diagnostics action: %@", action]};
}

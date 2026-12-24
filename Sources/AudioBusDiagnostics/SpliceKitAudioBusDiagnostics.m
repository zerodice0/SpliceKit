//
//  SpliceKitAudioBusDiagnostics.m
//  Installs and configures live audio-bus probes and records scoping window events.
//

#import "SpliceKit.h"

static IMP sOriginalAddScopingWindow = NULL;
static IMP sOriginalEnumerateScopingWindows = NULL;
static BOOL sAudioBusDiagnosticsInstalled = NO;
static _Atomic(BOOL) sAudioBusDiagnosticsEnabled = NO;
static BOOL sAudioBusDiagnosticsIncludeStacks = NO;
static NSUInteger sAudioBusDiagnosticsGeneration = 0;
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

static void SpliceKitAudioBusRecordScopingWindow(const void *list, const void *window, NSString *kind) {
    if (!sAudioBusDiagnosticsEnabled || !window) return;

    NSObject *lock = SpliceKitAudioBusDiagnosticsLock();
    BOOL includeStacks;
    NSUInteger generation;
    @synchronized (lock) {
        if (!sAudioBusDiagnosticsEnabled) return;
        includeStacks = sAudioBusDiagnosticsIncludeStacks;
        generation = sAudioBusDiagnosticsGeneration;
    }

    @autoreleasepool {
        NSMutableDictionary *event = [NSMutableDictionary dictionaryWithDictionary:@{
            @"kind": kind,
            @"windowListPointer": [NSString stringWithFormat:@"%p", list],
            @"scopingWindowPointer": [NSString stringWithFormat:@"%p", window],
            @"timestamp": @([[NSDate date] timeIntervalSince1970]),
            @"thread": [NSThread currentThread].name ?: ([NSThread isMainThread] ? @"main" : @"background")
        }];
        if (includeStacks) {
            NSArray *stack = [NSThread callStackSymbols];
            if (stack.count > 0) {
                event[@"callStack"] = [stack subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)18, stack.count))];
            }
        }

        @synchronized (lock) {
            if (!sAudioBusDiagnosticsEnabled || generation != sAudioBusDiagnosticsGeneration) return;
            event[@"sequence"] = @(++sAudioBusDiagnosticsSequence);
            [sAudioBusDiagnosticsEvents addObject:event];
            if (sAudioBusDiagnosticsEvents.count > sAudioBusDiagnosticsMaxEvents) {
                [sAudioBusDiagnosticsEvents removeObjectAtIndex:0];
            }
        }
    }
}

static void SpliceKitAudioBusDiagnostics_addScopingWindow(id self, SEL _cmd, void *window) {
    ((void (*)(id, SEL, void *))sOriginalAddScopingWindow)(self, _cmd, window);
    SpliceKitAudioBusRecordScopingWindow((__bridge const void *)self, window, @"addScopingWindow");
}

typedef void (^SKAudioEnumerateBlock)(void *, BOOL *);

static void SpliceKitAudioBusDiagnostics_enumerateScopingWindows(id self, SEL _cmd, SKAudioEnumerateBlock block) {
    void (*original)(id, SEL, SKAudioEnumerateBlock) = (void (*)(id, SEL, SKAudioEnumerateBlock))sOriginalEnumerateScopingWindows;
    if (!block || !sAudioBusDiagnosticsEnabled) {
        original(self, _cmd, block);
        return;
    }

    const void *list = (__bridge const void *)self;
    original(self, _cmd, ^(void *window, BOOL *stop) {
        SpliceKitAudioBusRecordScopingWindow(list, window, @"enumerateScopingWindows");
        block(window, stop);
    });
}

static BOOL SpliceKitAudioBusDiagnosticsInstall(void) {
    @synchronized (SpliceKitAudioBusDiagnosticsLock()) {
        if (sAudioBusDiagnosticsInstalled) return YES;

        Class cls = NSClassFromString(@"FFAudioDynamicScopingWindowList");
        Class superclass = class_getSuperclass(cls);
        SEL addSel = @selector(addScopingWindow:);
        SEL enumerateSel = @selector(enumerateScopingWindowsUsingBlock:);
        Method add = class_getInstanceMethod(cls, addSel);
        Method enumerate = class_getInstanceMethod(cls, enumerateSel);
        if (!add || add == class_getInstanceMethod(superclass, addSel) ||
            strcmp(method_getTypeEncoding(add), "v24@0:8^v16") != 0 ||
            !enumerate || enumerate == class_getInstanceMethod(superclass, enumerateSel) ||
            strcmp(method_getTypeEncoding(enumerate), "v24@0:8@?16") != 0) {
            SpliceKit_log(@"[AudioBusDiagnostics] Unsupported scoping window methods");
            return NO;
        }

        sOriginalAddScopingWindow = method_getImplementation(add);
        sOriginalEnumerateScopingWindows = method_getImplementation(enumerate);
        method_setImplementation(add, (IMP)SpliceKitAudioBusDiagnostics_addScopingWindow);
        method_setImplementation(enumerate, (IMP)SpliceKitAudioBusDiagnostics_enumerateScopingWindows);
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
        if ([SpliceKit_jsonNumber(params[@"storeHandles"]) boolValue]) {
            return @{@"error": @"Audio bus diagnostics cannot safely retain scoping window objects"};
        }
        if (!SpliceKitAudioBusDiagnosticsInstall()) return @{@"error": @"Could not install audio bus diagnostics"};

        NSNumber *maxEventsParam = SpliceKit_jsonNumber(params[@"maxEvents"]);
        NSUInteger maxEvents = maxEventsParam ? (NSUInteger)MIN(10000, MAX(1, maxEventsParam.doubleValue)) : 200;
        BOOL includeStacks = [SpliceKit_jsonNumber(params[@"includeStacks"]) boolValue];
        @synchronized (SpliceKitAudioBusDiagnosticsLock()) {
            [sAudioBusDiagnosticsEvents removeAllObjects];
            ++sAudioBusDiagnosticsGeneration;
            sAudioBusDiagnosticsMaxEvents = maxEvents;
            sAudioBusDiagnosticsIncludeStacks = includeStacks;
            sAudioBusDiagnosticsEnabled = YES;
        }

        return @{@"status": @"started",
                 @"installed": @YES,
                 @"maxEvents": @(maxEvents),
                 @"includeStacks": @(includeStacks),
                 @"storeHandles": @NO};
    }

    if ([action isEqualToString:@"stop"]) {
        @synchronized (SpliceKitAudioBusDiagnosticsLock()) {
            sAudioBusDiagnosticsEnabled = NO;
        }
        return @{@"status": @"stopped"};
    }

    if ([action isEqualToString:@"clear"]) {
        @synchronized (SpliceKitAudioBusDiagnosticsLock()) {
            ++sAudioBusDiagnosticsGeneration;
            [sAudioBusDiagnosticsEvents removeAllObjects];
        }
        return @{@"status": @"cleared"};
    }

    if ([action isEqualToString:@"state"]) {
        @synchronized (SpliceKitAudioBusDiagnosticsLock()) {
            return @{@"installed": @(sAudioBusDiagnosticsInstalled),
                     @"enabled": @(sAudioBusDiagnosticsEnabled),
                     @"includeStacks": @(sAudioBusDiagnosticsIncludeStacks),
                     @"storeHandles": @NO,
                     @"maxEvents": @(sAudioBusDiagnosticsMaxEvents),
                     @"eventCount": @(sAudioBusDiagnosticsEvents.count),
                     @"events": [sAudioBusDiagnosticsEvents copy]};
        }
    }

    if ([action isEqualToString:@"mediatorState"]) {
        return @{@"error": @"Final Cut Pro does not expose a safe snapshot of its live audio mediator"};
    }

    return @{@"error": [NSString stringWithFormat:@"Unknown audio bus diagnostics action: %@", action]};
}

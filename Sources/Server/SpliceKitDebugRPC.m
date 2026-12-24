//
//  SpliceKitDebugRPC.m
//  Exposes debug configuration keys, crash and thread diagnostics, the SDK loader, and hidden UI.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitDebugMethodHook.h"
#import <os/lock.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <stdlib.h>
#import <string.h>

@interface SpliceKitDebugMethodHook : NSObject {
@public
    atomic_bool observing;
    _Atomic(IMP) original;
}
@property(nonatomic) Method method;
@property(nonatomic) IMP trampoline;
@end

@implementation SpliceKitDebugMethodHook
@end

static os_unfair_lock sDebugMethodLock = OS_UNFAIR_LOCK_INIT;
static CFMutableSetRef sDebugMethods;
static _Thread_local BOOL sInsideDebugHook;

void SpliceKit_withoutDebugMethodObservation(dispatch_block_t execute) {
    BOOL wasInside = sInsideDebugHook;
    sInsideDebugHook = YES;
    @try { execute(); }
    @finally { sInsideDebugHook = wasInside; }
}

NSString *SpliceKit_debugMethodKey(NSString *className, NSString *selectorName, BOOL classMethod) {
    return [NSString stringWithFormat:@"%@%@.%@", classMethod ? @"+" : @"", className, selectorName];
}

NSString *SpliceKit_debugObjectLabel(id object) {
    return object ? [NSString stringWithFormat:@"<%s: %p>", object_getClassName(object), (__bridge void *)object] : @"nil";
}

static void SpliceKit_observeDebugMethod(SpliceKitDebugMethodHook *hook,
    void (^observe)(id, id), id receiver, id argument) {
    if (sInsideDebugHook || !atomic_load_explicit(&hook->observing, memory_order_relaxed)) return;
    sInsideDebugHook = YES;
    @try { observe(receiver, argument); }
    @catch (NSException *exception) { /* Diagnostics must not change the call. */ }
    @finally { sInsideDebugHook = NO; }
}

// Integer and pointer values travel in general registers, so one trampoline can pass them on.
static BOOL SpliceKit_isGeneralRegisterType(const char *type) {
    while (*type && strchr("rnNoORVA", *type)) type++;
    return *type && strchr("@#:cislqCISLQB*^", *type) != NULL;
}

static BOOL SpliceKit_canHookMethod(NSMethodSignature *signature, NSString *name) {
    static NSSet *lifetime;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lifetime = [NSSet setWithArray:@[@"dealloc", @"finalize", @"retain", @"release", @"autorelease",
            @"retainCount", @"_tryRetain", @"_isDeallocating", @"allowsWeakReference", @"retainWeakReference"]];
    });
    if (!signature || signature.numberOfArguments > 6 || [lifetime containsObject:name] || [name hasPrefix:@".cxx_"]) return NO;
    for (NSString *variadic in @[@"WithFormat:", @"appendFormat:", @":format:", @"WithObjects:", @"ObjectsAndKeys:"]) {
        if ([name hasSuffix:variadic]) return NO;
    }
    if (strcmp(signature.methodReturnType, @encode(void)) != 0 &&
        !SpliceKit_isGeneralRegisterType(signature.methodReturnType)) return NO;
    for (NSUInteger i = 2; i < signature.numberOfArguments; i++) {
        if (!SpliceKit_isGeneralRegisterType([signature getArgumentTypeAtIndex:i])) return NO;
    }
    return YES;
}

SpliceKitDebugMethodHook *SpliceKit_installDebugMethodHook(Class cls, SEL selector, BOOL classMethod,
    void (^observe)(id, id), NSMutableDictionary *metadata, NSString **error) {
    Class target = classMethod ? object_getClass(cls) : cls;
    Method method = class_getInstanceMethod(target, selector);
    if (!method) {
        *error = [NSString stringWithFormat:@"Method not found: %@", NSStringFromSelector(selector)];
        return nil;
    }
    unsigned count = 0;
    Method *methods = class_copyMethodList(target, &count);
    BOOL direct = NO;
    for (unsigned i = 0; i < count; i++) {
        if (methods[i] == method) { direct = YES; break; }
    }
    free(methods);
    if (!direct) {
        *error = @"Method must be implemented by the specified class";
        return nil;
    }

    const char *encoding = method_getTypeEncoding(method);
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:encoding];
    NSUInteger args = signature.numberOfArguments;
    if (!SpliceKit_canHookMethod(signature, NSStringFromSelector(selector))) {
        *error = @"Unsupported method: only up to four integer, pointer or object arguments and such a result can be intercepted, and no variadic or object-lifetime methods";
        return nil;
    }
    BOOL hasObjectArgument = args > 2 && [signature getArgumentTypeAtIndex:2][0] == '@';
    metadata[@"argCount"] = @(args);
    metadata[@"typeEncoding"] = @(encoding);

    static dispatch_once_t once;
    dispatch_once(&once, ^{ sDebugMethods = CFSetCreateMutable(NULL, 0, NULL); });
    SpliceKitDebugMethodHook *hook = [SpliceKitDebugMethodHook new];
    hook.method = method;
    atomic_init(&hook->observing, true);
    atomic_init(&hook->original, NULL);
    // Registers beyond the real arguments hold leftovers that the original ignores.
    IMP trampoline = imp_implementationWithBlock(^uintptr_t(id receiver, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t d) {
        SpliceKit_observeDebugMethod(hook, observe, receiver, hasObjectArgument ? (__bridge id)(void *)a : nil);
        typedef uintptr_t (*Original)(id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t);
        return ((Original)atomic_load(&hook->original))(receiver, selector, a, b, c, d);
    });
    if (!trampoline) {
        *error = @"Could not create method hook";
        return nil;
    }
    hook.trampoline = trampoline;
    os_unfair_lock_lock(&sDebugMethodLock);
    if (CFSetContainsValue(sDebugMethods, method)) {
        os_unfair_lock_unlock(&sDebugMethodLock);
        imp_removeBlock(trampoline);
        *error = @"Method already has a trace or breakpoint";
        return nil;
    }
    CFSetAddValue(sDebugMethods, method);
    atomic_store(&hook->original, method_getImplementation(method));
    atomic_store(&hook->original, method_setImplementation(method, trampoline));
    os_unfair_lock_unlock(&sDebugMethodLock);
    return hook;
}

void SpliceKit_removeDebugMethodHook(SpliceKitDebugMethodHook *hook) {
    os_unfair_lock_lock(&sDebugMethodLock);
    atomic_store(&hook->observing, false);
    if (method_getImplementation(hook.method) == hook.trampoline) {
        method_setImplementation(hook.method, atomic_load(&hook->original));
    }
    CFSetRemoveValue(sDebugMethods, hook.method);
    os_unfair_lock_unlock(&sDebugMethodLock);
    // An in-flight objc_msgSend may still enter the old trampoline.
}

#pragma mark - Debug & Diagnostics
//
// Exposes FCP's hidden developer tools: TimelineKit visual overlays (TLK* keys),
// ProAppSupport logging, video decoder diagnostics, GPU logging, and frame rate
// monitoring. All controlled through NSUserDefaults and CFPreferences.
//

// All known TLK debug UserDefaults keys
NSArray *SpliceKit_tlkDebugKeys(void) {
    return @[
        // Visual overlays
        @"TLKShowItemLaneIndex",
        @"TLKShowMisalignedEdges",
        @"TLKShowRenderBar",
        @"TLKShowHiddenGapItems",        // via showHiddenGapItems
        @"TLKShowHiddenItemHeaders",     // via showHiddenItemHeaders
        @"TLKShowInvalidLayoutRects",    // via showInvalidLayoutRects
        @"TLKShowContainerBounds",       // via showContainerBounds
        @"TLKShowContentLayers",         // via showContentLayers
        @"TLKShowRulerBounds",           // via showRulerBounds
        @"TLKShowUsedRegion",            // via showUsedRegion
        @"TLKShowZeroHeightSpineItems",  // via showZeroHeightSpineItems
        // Logging
        @"TLKLogVisibleLayerChanges",
        @"TLKLogParts",
        @"TLKLogReloadRequests",         // via logReloadRequests
        @"TLKLogRecyclingLayerChanges",  // via logRecyclingLayerChanges
        @"TLKLogVisibleRectChanges",     // via logVisibleRectChanges
        @"TLKLogSegmentationStatistics", // via logSegmentationStatistics
        // Performance / rendering
        @"TLKPerformanceMonitorEnabled",
        @"TLKDebugColorChangedObjects",  // via debugColorChangedObjects
        @"TLKDebugLayoutConstraints",    // via debugLayoutConstraints
        @"TLKDebugErrorsAndWarnings",    // via debugErrorsAndWarnings
        @"TLKDisableItemContents",
        @"TLKLoadDebugMicaAssets",       // via loadDebugMicaAssets
        @"TLKForceLayoutOnDrag",         // via forceLayoutOnDrag
        @"TLKOptimizedReload",
        @"TLKOptimizedZooming",
        @"TLKLegacyLayout",
        @"TLKColorizesLanes",            // via colorizesLanes
        @"TLKViewStateUsesLanePositions",
        @"TLKEnableUpdateFilmstripsForItemComponentFragments",
        @"TLKItemLayerContentsOperations",
        // Raw debug keys
        @"DebugKeyItemVideoFilmstripsDisabled",
        @"DebugKeyItemBackgroundDisabled",
        @"DebugKeyItemAudioWaveformsDisabled",
    ];
}

// All known CFPreferences debug keys (integer or bool)
NSDictionary *SpliceKit_cfprefsDebugKeys(void) {
    return @{
        @"VideoDecoderLogLevelInNLE": @"int",
        @"FrameDropLogLevel": @"int",
        @"GPU_LOGGING": @"bool",
        @"EnableScheduledReadAudioLogging": @"bool",
        @"EnableLibraryUpdateHistoryValidation": @"bool",
        @"FFVAMLSaveTranscription": @"bool",
    };
}

// ProAppSupport log level names
NSArray *SpliceKit_logLevelNames(void) {
    return @[@"trace", @"debug", @"info", @"warning", @"error", @"failure"];
}

// ProAppSupport log category names (matching PASLogCategory class methods)
NSArray *SpliceKit_logCategoryNames(void) {
    return @[
        @"dev", @"player", @"sequenceEditor", @"camera", @"inspector",
        @"director", @"voiceover", @"selection", @"network", @"theme",
        @"share", @"analysisKit", @"backgroundTasks", @"angleEditor",
        @"lessons", @"onboarding", @"userNotifications", @"ui", @"all"
    ];
}

#pragma mark - Debug: Crash Handler
//
static os_unfair_lock sCrashLock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray<NSDictionary *> *sCrashLog;
static _Atomic(NSUncaughtExceptionHandler *) sPreviousExceptionHandler;

static void SpliceKit_exceptionHandler(NSException *exception) {
    NSUncaughtExceptionHandler *previous = atomic_load(&sPreviousExceptionHandler);
    @try {
        if (os_unfair_lock_trylock(&sCrashLock)) {
            @try {
                [sCrashLog addObject:@{
                    @"type": @"exception",
                    @"name": exception.name ?: @"unknown",
                    @"reason": exception.reason ?: @"unknown",
                    @"callStack": exception.callStackSymbols ?: @[],
                    @"userInfo": SpliceKit_debugObjectLabel(exception.userInfo),
                    @"timestamp": @(NSDate.date.timeIntervalSince1970)
                }];
            } @finally {
                os_unfair_lock_unlock(&sCrashLock);
            }
        }
        if (!previous) {
            SpliceKit_log(@"[CRASH] Uncaught exception: %@ - %@\n%@", exception.name,
                          exception.reason, [exception.callStackSymbols componentsJoinedByString:@"\n"]);
        }
    } @catch (NSException *reportError) {
        // The existing handler must still run if our diagnostics fail.
    } @finally {
        if (previous) previous(exception);
    }
}

static void SpliceKit_signalHandler(int sig) {
    SpliceKit_flushLogOnFatalSignal(sig);
    signal(sig, SIG_DFL);
    raise(sig);
}

// debug.crashHandler
// {"method":"debug.crashHandler","params":{"action":"install"}}
// {"method":"debug.crashHandler","params":{"action":"getLog"}}
// {"method":"debug.crashHandler","params":{"action":"clearLog"}}
// {"method":"debug.crashHandler","params":{"action":"status"}}
NSDictionary *SpliceKit_handleDebugCrashHandler(NSDictionary *params) {
    NSString *act = params[@"action"] ?: @"install";

    os_unfair_lock_lock(&sCrashLock);
    @try {
        if ([act isEqualToString:@"install"]) {
            if (sCrashLog) return @{@"status": @"ok", @"message": @"Crash handler already installed"};
            sCrashLog = [NSMutableArray array];
            atomic_store(&sPreviousExceptionHandler, NSGetUncaughtExceptionHandler());
            NSSetUncaughtExceptionHandler(SpliceKit_exceptionHandler);
            const int signals[] = {SIGABRT, SIGSEGV, SIGBUS, SIGFPE, SIGILL};
            for (NSUInteger i = 0; i < sizeof(signals) / sizeof(*signals); i++) {
                struct sigaction current;
                if (sigaction(signals[i], NULL, &current) == 0 && current.sa_handler == SIG_DFL) {
                    signal(signals[i], SpliceKit_signalHandler);
                }
            }
            return @{@"status": @"ok", @"message": @"Crash handler installed (exceptions + signals)"};
        }
        if ([act isEqualToString:@"status"]) {
            return @{@"installed": sCrashLog ? @YES : @NO, @"crashCount": @(sCrashLog.count)};
        }
        if ([act isEqualToString:@"getLog"]) {
            return @{@"crashes": [sCrashLog copy] ?: @[], @"count": @(sCrashLog.count)};
        }
        if ([act isEqualToString:@"clearLog"]) {
            [sCrashLog removeAllObjects];
            return @{@"status": @"ok", @"message": @"Crash log cleared"};
        }
        return @{@"error": [NSString stringWithFormat:@"Unknown action: %@", act]};
    } @finally {
        os_unfair_lock_unlock(&sCrashLock);
    }
}

#pragma mark - Debug: Thread Inspection
//
// Uses Mach kernel APIs to enumerate all ~45 threads in FCP's process.
// Detailed mode shows per-thread CPU usage, run state, and stack traces.
//

// debug.threads
// {"method":"debug.threads","params":{}}
// {"method":"debug.threads","params":{"detailed":true}}
NSDictionary *SpliceKit_handleDebugThreads(NSDictionary *params) {
    BOOL detailed = [params[@"detailed"] boolValue];

    // Current thread info
    NSThread *currentThread = [NSThread currentThread];
    NSMutableDictionary *currentInfo = [NSMutableDictionary dictionary];
    currentInfo[@"name"] = currentThread.name.length ? currentThread.name : @"(unnamed)";
    currentInfo[@"isMain"] = @(currentThread.isMainThread);
    currentInfo[@"qualityOfService"] = @(currentThread.qualityOfService);
    currentInfo[@"stackSize"] = @(currentThread.stackSize);
    currentInfo[@"current"] = @YES;
    if (detailed) {
        currentInfo[@"callStack"] = [NSThread callStackSymbols];
    }

    // Get main thread info
    __block NSMutableDictionary *mainInfo = nil;
    if (!currentThread.isMainThread) {
        SpliceKit_executeOnMainThread(^{
            mainInfo = [NSMutableDictionary dictionary];
            mainInfo[@"name"] = @"main";
            mainInfo[@"isMain"] = @YES;
            if (detailed) {
                mainInfo[@"callStack"] = [NSThread callStackSymbols];
            }
        });
        if (!mainInfo) return @{@"error": @"Could not inspect the main thread"};
    }

    // Get all operation queues we know about
    NSMutableArray *queues = [NSMutableArray array];

    // Main queue
    NSOperationQueue *mainQueue = [NSOperationQueue mainQueue];
    [queues addObject:@{
        @"name": mainQueue.name ?: @"mainQueue",
        @"operationCount": @(mainQueue.operationCount),
        @"maxConcurrent": @(mainQueue.maxConcurrentOperationCount),
        @"suspended": @(mainQueue.isSuspended)
    }];

    // Try to get FCP's background task queue
    Class bgClass = NSClassFromString(@"FFBackgroundTaskQueue");
    if (bgClass) {
        id shared = nil;
        SEL sharedSel = NSSelectorFromString(@"sharedQueue");
        if ([bgClass respondsToSelector:sharedSel]) {
            shared = ((id (*)(id, SEL))objc_msgSend)(bgClass, sharedSel);
        }
        if (shared) {
            NSString *desc = [shared description];
            if (desc.length > 300) desc = [desc substringToIndex:300];
            [queues addObject:@{@"name": @"FFBackgroundTaskQueue", @"description": desc}];
        }
    }

    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"currentThread"] = currentInfo;
    if (mainInfo) result[@"mainThread"] = mainInfo;
    result[@"operationQueues"] = queues;

    // pthread count via mach
    thread_act_array_t threads;
    mach_msg_type_number_t threadCount;
    if (task_threads(mach_task_self(), &threads, &threadCount) == KERN_SUCCESS) {
        result[@"totalThreadCount"] = @(threadCount);
        if (detailed) {
            NSMutableArray *threadInfos = [NSMutableArray array];
            for (mach_msg_type_number_t i = 0; i < threadCount && i < 64; i++) {
                thread_basic_info_data_t info;
                mach_msg_type_number_t infoCount = THREAD_BASIC_INFO_COUNT;
                if (thread_info(threads[i], THREAD_BASIC_INFO, (thread_info_t)&info, &infoCount) == KERN_SUCCESS) {
                    [threadInfos addObject:@{
                        @"index": @(i),
                        @"cpuUsage": @(info.cpu_usage / 10.0), // TH_USAGE_SCALE = 1000
                        @"userTime": @(info.user_time.seconds + info.user_time.microseconds / 1e6),
                        @"systemTime": @(info.system_time.seconds + info.system_time.microseconds / 1e6),
                        @"runState": @(info.run_state), // 1=running, 2=stopped, 3=waiting
                        @"suspended": @(info.suspend_count > 0)
                    }];
                }
            }
            result[@"threads"] = threadInfos;
        }
        // Deallocate
        for (mach_msg_type_number_t i = 0; i < threadCount; i++) {
            mach_port_deallocate(mach_task_self(), threads[i]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)threads,
                      threadCount * sizeof(thread_act_t));
    }

    return result;
}

#pragma mark - Debug: Shared SDK Loader
NSDictionary *SpliceKit_handleDebugLoadPlugin(NSDictionary *params) {
    return SpliceKitV2DebugLoad(params);
}

#pragma mark - Debug: Hidden UI (Settings Panel + Menu Bar)

// debug.showSettingsPanel — rebuilds FCP's missing Debug preferences pane
// and injects it into the Settings window. Implementation lives in
// SpliceKitDebugUI.m (ObjC-heavy view construction + LKPreferences ivar patching).
NSDictionary *SpliceKit_handleDebugShowSettingsPanel(NSDictionary *params) {
    NSString *act = params[@"action"] ?: @"install";
    if ([act isEqualToString:@"status"]) {
        return @{@"installed": @(SpliceKit_isDebugSettingsPanelInstalled())};
    }
    if ([act isEqualToString:@"uninstall"] || [act isEqualToString:@"remove"]) {
        BOOL ok = SpliceKit_uninstallDebugSettingsPanel();
        return @{@"status": ok ? @"ok" : @"error",
                 @"installed": @(SpliceKit_isDebugSettingsPanelInstalled())};
    }
    BOOL ok = SpliceKit_installDebugSettingsPanel();
    if (!ok) {
        return @{@"error": @"Failed to install Debug settings panel — see SpliceKit log"};
    }
    return @{@"status": @"ok",
             @"installed": @(SpliceKit_isDebugSettingsPanelInstalled()),
             @"note": @"Open Final Cut Pro → Settings to see the Debug tab."};
}

// debug.installMenuBar — adds the "Debug" top-level menu back to the menu bar.
NSDictionary *SpliceKit_handleDebugInstallMenuBar(NSDictionary *params) {
    NSString *act = params[@"action"] ?: @"install";
    if ([act isEqualToString:@"status"]) {
        return @{@"installed": @(SpliceKit_isDebugMenuBarInstalled())};
    }
    if ([act isEqualToString:@"uninstall"] || [act isEqualToString:@"remove"]) {
        BOOL ok = SpliceKit_uninstallDebugMenuBar();
        return @{@"status": ok ? @"ok" : @"error",
                 @"installed": @(SpliceKit_isDebugMenuBarInstalled())};
    }
    BOOL ok = SpliceKit_installDebugMenuBar();
    if (!ok) {
        return @{@"error": @"Failed to install Debug menu bar — see SpliceKit log"};
    }
    return @{@"status": @"ok",
             @"installed": @(SpliceKit_isDebugMenuBarInstalled())};
}

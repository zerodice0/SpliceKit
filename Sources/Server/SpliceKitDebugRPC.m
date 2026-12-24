//
//  SpliceKitDebugRPC.m
//  Exposes debug configuration keys, crash and thread diagnostics, the SDK loader, and hidden UI.
//

#import "SpliceKitServerInternal.h"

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
// Catches NSExceptions and Unix signals (SIGABRT, SIGSEGV, SIGBUS) with full
// stack traces. Replaces debugger crash catching for when lldb isn't attached.
//
static BOOL sCrashHandlerInstalled = NO;
static NSMutableArray<NSDictionary *> *sCrashLog = nil;

static void SpliceKit_exceptionHandler(NSException *exception) {
    NSDictionary *info = @{
        @"type": @"exception",
        @"name": exception.name ?: @"unknown",
        @"reason": exception.reason ?: @"unknown",
        @"callStack": [exception callStackSymbols] ?: @[],
        @"userInfo": [exception.userInfo description] ?: @"nil",
        @"timestamp": @([[NSDate date] timeIntervalSince1970])
    };
    if (sCrashLog) [sCrashLog addObject:info];

    SpliceKit_log(@"[CRASH] Uncaught exception: %@ - %@", exception.name, exception.reason);
    for (NSString *frame in [exception callStackSymbols]) {
        SpliceKit_log(@"  %@", frame);
    }

    // Broadcast to any connected clients
    SpliceKit_broadcastEvent(@{@"type": @"crash", @"data": info});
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

    if ([act isEqualToString:@"install"]) {
        if (sCrashHandlerInstalled) {
            return @{@"status": @"ok", @"message": @"Crash handler already installed"};
        }
        sCrashLog = [NSMutableArray array];
        NSSetUncaughtExceptionHandler(SpliceKit_exceptionHandler);
        signal(SIGABRT, SpliceKit_signalHandler);
        signal(SIGSEGV, SpliceKit_signalHandler);
        signal(SIGBUS,  SpliceKit_signalHandler);
        signal(SIGFPE,  SpliceKit_signalHandler);
        signal(SIGILL,  SpliceKit_signalHandler);
        sCrashHandlerInstalled = YES;
        return @{@"status": @"ok", @"message": @"Crash handler installed (exceptions + signals)"};
    }

    if ([act isEqualToString:@"status"]) {
        return @{@"installed": @(sCrashHandlerInstalled),
                 @"crashCount": @(sCrashLog ? sCrashLog.count : 0)};
    }

    if ([act isEqualToString:@"getLog"]) {
        return @{@"crashes": sCrashLog ?: @[], @"count": @(sCrashLog ? sCrashLog.count : 0)};
    }

    if ([act isEqualToString:@"clearLog"]) {
        [sCrashLog removeAllObjects];
        return @{@"status": @"ok", @"message": @"Crash log cleared"};
    }

    return @{@"error": [NSString stringWithFormat:@"Unknown action: %@", act]};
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
        dispatch_sync(dispatch_get_main_queue(), ^{
            mainInfo = [NSMutableDictionary dictionary];
            mainInfo[@"name"] = @"main";
            mainInfo[@"isMain"] = @YES;
            if (detailed) {
                mainInfo[@"callStack"] = [NSThread callStackSymbols];
            }
        });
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

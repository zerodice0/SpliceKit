//
//  SpliceKitViewer.m
//  Viewer zoom, pinch-to-zoom and screenshots.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Viewer Pinch-to-Zoom

// Injects magnifyWithEvent: into FFPlayerView so trackpad pinch gestures zoom the viewer.
// Gated by NSUserDefaults key "SpliceKitViewerPinchZoom".
static NSString * const kSpliceKitViewerPinchZoom = @"SpliceKitViewerPinchZoom";
static BOOL sViewerPinchZoomInstalled = NO;

// The injected magnifyWithEvent: handler for FFPlayerView
static void SpliceKit_FFPlayerView_magnifyWithEvent(id self, SEL _cmd, NSEvent *event) {
    // Get playerVideoModule from the view
    SEL pvmSel = NSSelectorFromString(@"playerVideoModule");
    if (![self respondsToSelector:pvmSel]) return;
    id videoModule = ((id (*)(id, SEL))objc_msgSend)(self, pvmSel);
    if (!videoModule) return;

    // Read current zoom factor
    SEL zfSel = NSSelectorFromString(@"zoomFactor");
    if (![videoModule respondsToSelector:zfSel]) return;
    float currentZoom = ((float (*)(id, SEL))objc_msgSend)(videoModule, zfSel);

    // If zoom is 0 (Fit mode), read the reported zoom to get the actual scale
    if (currentZoom == 0.0f) {
        SEL reportedSel = NSSelectorFromString(@"reportedZoomFactor");
        if ([videoModule respondsToSelector:reportedSel]) {
            currentZoom = ((float (*)(id, SEL))objc_msgSend)(videoModule, reportedSel);
        }
        if (currentZoom == 0.0f) currentZoom = 1.0f;
    }

    // Compute new zoom: magnification is the pinch delta (-1 to +1 range per gesture)
    CGFloat magnification = event.magnification;
    float newZoom = currentZoom * (1.0f + (float)magnification);

    // Clamp to reasonable range (6.25% to 800%)
    if (newZoom < 0.0625f) newZoom = 0.0625f;
    if (newZoom > 8.0f) newZoom = 8.0f;

    // Apply
    SEL setSel = NSSelectorFromString(@"setZoomFactor:");
    if ([videoModule respondsToSelector:setSel]) {
        ((void (*)(id, SEL, float))objc_msgSend)(videoModule, setSel, newZoom);
    }
}

// Swizzled scrollWheel: — pans the viewer when zoomed in, falls through to original otherwise
static IMP sOrigScrollWheel = NULL;

static void SpliceKit_FFPlayerView_scrollWheel(id self, SEL _cmd, NSEvent *event) {
    // Get playerVideoModule
    SEL pvmSel = NSSelectorFromString(@"playerVideoModule");
    id videoModule = [self respondsToSelector:pvmSel]
        ? ((id (*)(id, SEL))objc_msgSend)(self, pvmSel) : nil;

    if (videoModule) {
        SEL zfSel = NSSelectorFromString(@"zoomFactor");
        float zoom = [videoModule respondsToSelector:zfSel]
            ? ((float (*)(id, SEL))objc_msgSend)(videoModule, zfSel) : 0.0f;

        // Only pan when actually zoomed in (zoomFactor > 0 means not in Fit mode)
        if (zoom > 0.0f) {
            SEL originSel = NSSelectorFromString(@"origin");
            SEL setOriginSel = NSSelectorFromString(@"setOrigin:");
            if ([videoModule respondsToSelector:originSel] &&
                [videoModule respondsToSelector:setOriginSel]) {

                CGPoint origin = ((CGPoint (*)(id, SEL))objc_msgSend)(videoModule, originSel);

                // scrollingDeltaX/Y give trackpad two-finger scroll deltas
                CGFloat dx = event.scrollingDeltaX;
                CGFloat dy = event.scrollingDeltaY;

                // If hasPreciseScrollingDeltas (trackpad), use directly;
                // otherwise (mouse wheel), scale up
                if (!event.hasPreciseScrollingDeltas) {
                    dx *= 10.0;
                    dy *= 10.0;
                }

                origin.x += dx;
                origin.y -= dy; // flip Y — scroll down should pan down (move origin up)

                ((void (*)(id, SEL, CGPoint))objc_msgSend)(videoModule, setOriginSel, origin);
                return; // consumed — don't pass to original
            }
        }
    }

    // Not zoomed in or couldn't get module — call original handler
    if (sOrigScrollWheel) {
        ((void (*)(id, SEL, NSEvent *))sOrigScrollWheel)(self, _cmd, event);
    }
}

static IMP sOrigMagnifyWithEvent = NULL;

void SpliceKit_installViewerPinchZoom(void) {
    if (sViewerPinchZoomInstalled) return;

    Class playerView = objc_getClass("FFPlayerView");
    if (!playerView) {
        SpliceKit_log(@"[ViewerZoom] FFPlayerView not found — skipping pinch-to-zoom install");
        return;
    }

    SEL magnifySel = @selector(magnifyWithEvent:);

    // class_addMethod only adds if the class itself doesn't directly implement it
    // (it won't be fooled by superclass methods like NSResponder's default)
    BOOL added = class_addMethod(playerView, magnifySel,
                                 (IMP)SpliceKit_FFPlayerView_magnifyWithEvent,
                                 "v@:@"); // void, self, _cmd, NSEvent*
    if (added) {
        SpliceKit_log(@"[ViewerZoom] Added magnifyWithEvent: to FFPlayerView — pinch-to-zoom enabled");
    } else {
        // FFPlayerView directly implements magnifyWithEvent: — swizzle it
        Method m = class_getInstanceMethod(playerView, magnifySel);
        if (m) {
            sOrigMagnifyWithEvent = method_setImplementation(m, (IMP)SpliceKit_FFPlayerView_magnifyWithEvent);
            SpliceKit_log(@"[ViewerZoom] Swizzled magnifyWithEvent: on FFPlayerView — pinch-to-zoom enabled");
        } else {
            SpliceKit_log(@"[ViewerZoom] Failed to install magnifyWithEvent: on FFPlayerView");
        }
    }

    // Swizzle scrollWheel: for two-finger panning when zoomed in
    SEL scrollSel = @selector(scrollWheel:);
    Method scrollMethod = class_getInstanceMethod(playerView, scrollSel);
    if (scrollMethod) {
        sOrigScrollWheel = method_setImplementation(scrollMethod, (IMP)SpliceKit_FFPlayerView_scrollWheel);
        SpliceKit_log(@"[ViewerZoom] Swizzled scrollWheel: on FFPlayerView — two-finger pan enabled");
    }

    sViewerPinchZoomInstalled = YES;
}

void SpliceKit_removeViewerPinchZoom(void) {
    if (!sViewerPinchZoomInstalled) return;

    Class playerView = objc_getClass("FFPlayerView");
    if (!playerView) return;

    // Restore magnifyWithEvent:
    SEL magnifySel = @selector(magnifyWithEvent:);
    Method m = class_getInstanceMethod(playerView, magnifySel);
    if (m) {
        if (sOrigMagnifyWithEvent) {
            method_setImplementation(m, sOrigMagnifyWithEvent);
            sOrigMagnifyWithEvent = NULL;
        } else {
            Class nsResponder = [NSResponder class];
            Method superMethod = class_getInstanceMethod(nsResponder, magnifySel);
            if (superMethod) {
                method_setImplementation(m, method_getImplementation(superMethod));
            }
        }
    }

    // Restore scrollWheel:
    if (sOrigScrollWheel) {
        SEL scrollSel = @selector(scrollWheel:);
        Method sm = class_getInstanceMethod(playerView, scrollSel);
        if (sm) {
            method_setImplementation(sm, sOrigScrollWheel);
        }
        sOrigScrollWheel = NULL;
    }

    sViewerPinchZoomInstalled = NO;
    SpliceKit_log(@"[ViewerZoom] Disabled pinch-to-zoom and pan on FFPlayerView");
}

void SpliceKit_setViewerPinchZoomEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kSpliceKitViewerPinchZoom];
    if (enabled) {
        SpliceKit_installViewerPinchZoom();
    } else {
        SpliceKit_removeViewerPinchZoom();
    }
}

BOOL SpliceKit_isViewerPinchZoomEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kSpliceKitViewerPinchZoom];
}

#pragma mark - Viewer Zoom RPC Handlers
NSDictionary *SpliceKit_handleViewerGetZoom(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id player = SpliceKit_getPlayerModule();
            if (!player) { result = @{@"error": @"No player module found"}; return; }

            SEL vmSel = NSSelectorFromString(@"videoModule");
            if (![player respondsToSelector:vmSel]) { result = @{@"error": @"No videoModule on player"}; return; }
            id videoModule = ((id (*)(id, SEL))objc_msgSend)(player, vmSel);
            if (!videoModule) { result = @{@"error": @"videoModule is nil"}; return; }

            SEL zfSel = NSSelectorFromString(@"zoomFactor");
            float zoom = ((float (*)(id, SEL))objc_msgSend)(videoModule, zfSel);

            float reportedZoom = zoom;
            SEL reportedSel = NSSelectorFromString(@"reportedZoomFactor");
            if ([videoModule respondsToSelector:reportedSel]) {
                reportedZoom = ((float (*)(id, SEL))objc_msgSend)(videoModule, reportedSel);
            }

            result = @{
                @"zoomFactor": @(zoom),
                @"reportedZoomFactor": @(reportedZoom),
                @"percentage": @(reportedZoom * 100.0f),
                @"isFitMode": @(zoom == 0.0f),
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

NSDictionary *SpliceKit_handleViewerSetZoom(NSDictionary *params) {
    NSNumber *zoomNum = params[@"zoom"];
    if (!zoomNum) return @{@"error": @"'zoom' parameter required (float: 0.0=fit, 1.0=100%, etc.)"};
    float zoom = [zoomNum floatValue];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id player = SpliceKit_getPlayerModule();
            if (!player) { result = @{@"error": @"No player module found"}; return; }

            SEL vmSel = NSSelectorFromString(@"videoModule");
            if (![player respondsToSelector:vmSel]) { result = @{@"error": @"No videoModule on player"}; return; }
            id videoModule = ((id (*)(id, SEL))objc_msgSend)(player, vmSel);
            if (!videoModule) { result = @{@"error": @"videoModule is nil"}; return; }

            SEL setSel = NSSelectorFromString(@"setZoomFactor:");
            if (![videoModule respondsToSelector:setSel]) { result = @{@"error": @"setZoomFactor: not available"}; return; }

            ((void (*)(id, SEL, float))objc_msgSend)(videoModule, setSel, zoom);

            result = @{
                @"status": @"ok",
                @"zoomFactor": @(zoom),
                @"percentage": zoom == 0.0f ? @"fit" : @(zoom * 100.0f),
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

static id SpliceKit_backgroundRenderSharedObject(NSString *className, NSArray<NSString *> *selectorNames) {
    Class cls = NSClassFromString(className);
    if (!cls) return nil;

    for (NSString *selectorName in selectorNames) {
        SEL sel = NSSelectorFromString(selectorName);
        if ([cls respondsToSelector:sel]) {
            return ((id (*)(id, SEL))objc_msgSend)(cls, sel);
        }
    }

    return nil;
}

static id SpliceKit_backgroundRenderValueForKey(id obj, NSString *key) {
    if (!obj || key.length == 0) return nil;
    @try {
        return [obj valueForKey:key];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static id SpliceKit_backgroundRenderJSONValue(id value) {
    if (!value) return [NSNull null];

    if ([value isKindOfClass:[NSString class]] || [value isKindOfClass:[NSNumber class]] || value == [NSNull null]) {
        return value;
    }

    if ([value isKindOfClass:[NSDate class]]) {
        NSDate *date = (NSDate *)value;
        return @{
            @"description": date.description ?: @"",
            @"secondsFromNow": @([date timeIntervalSinceNow]),
            @"timeIntervalSince1970": @([date timeIntervalSince1970]),
        };
    }

    if ([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *items = [NSMutableArray array];
        for (id item in (NSArray *)value) {
            [items addObject:SpliceKit_backgroundRenderJSONValue(item)];
        }
        return items;
    }

    if ([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *dict = [NSMutableDictionary dictionary];
        [(NSDictionary *)value enumerateKeysAndObjectsUsingBlock:^(id key, id obj, __unused BOOL *stop) {
            NSString *jsonKey = [key isKindOfClass:[NSString class]] ? key : [key description];
            dict[jsonKey ?: @"<null>"] = SpliceKit_backgroundRenderJSONValue(obj);
        }];
        return dict;
    }

    return [value description] ?: [NSNull null];
}

static NSDictionary *SpliceKit_backgroundRenderDescribeQueue(NSOperationQueue *queue, NSString *name) {
    if (!queue) return @{};

    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"name"] = name ?: queue.name ?: @"";
    result[@"operationCount"] = @(queue.operationCount);
    result[@"maxConcurrentOperationCount"] = @(queue.maxConcurrentOperationCount);
    result[@"suspended"] = @(queue.isSuspended);
    result[@"qualityOfService"] = @(queue.qualityOfService);
    return result;
}

static NSDictionary *SpliceKit_collectBackgroundRenderStatusOnMainThread(void) {
    id bgQueue = SpliceKit_backgroundRenderSharedObject(@"FFBackgroundTaskQueue", @[@"sharedInstance", @"sharedQueue"]);
    id bgManager = SpliceKit_backgroundRenderSharedObject(@"FFBackgroundRenderManager", @[@"sharedInstance", @"copySharedInstance"]);
    id rendererManager = SpliceKit_backgroundRenderSharedObject(@"FFHGRendererManager", @[@"sharedManager", @"sharedInstance"]);
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"available"] = @((bgQueue != nil) || (bgManager != nil));

    if (bgQueue) {
        NSMutableDictionary *queueStatus = [NSMutableDictionary dictionary];
        queueStatus[@"class"] = NSStringFromClass([bgQueue class]) ?: @"";

        SEL inLOSel = NSSelectorFromString(@"inLowOverheadMode");
        if ([bgQueue respondsToSelector:inLOSel]) {
            queueStatus[@"inLowOverheadMode"] = @(((BOOL (*)(id, SEL))objc_msgSend)(bgQueue, inLOSel));
        }

        id loExitTime = SpliceKit_backgroundRenderValueForKey(bgQueue, @"_loExitTime");
        if (loExitTime) queueStatus[@"lowOverheadExitTime"] = SpliceKit_backgroundRenderJSONValue(loExitTime);

        NSOperationQueue *generalQueue = SpliceKit_backgroundRenderValueForKey(bgQueue, @"_generalQueue");
        if (generalQueue) {
            queueStatus[@"generalQueue"] = SpliceKit_backgroundRenderDescribeQueue(generalQueue, generalQueue.name);
        }

        NSDictionary *runGroups = SpliceKit_backgroundRenderValueForKey(bgQueue, @"_runGroups");
        if ([runGroups isKindOfClass:[NSDictionary class]]) {
            NSMutableArray *runGroupStates = [NSMutableArray array];
            NSArray *sortedKeys = [[runGroups allKeys] sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
            for (id key in sortedKeys) {
                id queueObj = runGroups[key];
                if ([queueObj isKindOfClass:[NSOperationQueue class]]) {
                    NSDictionary *queueDesc = SpliceKit_backgroundRenderDescribeQueue((NSOperationQueue *)queueObj, [key description]);
                    [runGroupStates addObject:queueDesc];
                    if ([[key description] isEqualToString:@"Background Render"]) {
                        queueStatus[@"backgroundRenderQueue"] = queueDesc;
                    }
                }
            }
            queueStatus[@"runGroups"] = runGroupStates;
        }

        result[@"taskQueue"] = queueStatus;
    }

    if (bgManager) {
        NSMutableDictionary *managerStatus = [NSMutableDictionary dictionary];
        managerStatus[@"class"] = NSStringFromClass([bgManager class]) ?: @"";

        for (NSString *key in @[@"_suspended", @"_loOverhead", @"_autoStart", @"_autoStartDelay", @"_reportedFullyComplete"]) {
            id value = SpliceKit_backgroundRenderValueForKey(bgManager, key);
            if (value) {
                NSString *cleanKey = [key hasPrefix:@"_"] ? [key substringFromIndex:1] : key;
                managerStatus[cleanKey] = SpliceKit_backgroundRenderJSONValue(value);
            }
        }

        id earliestRunTime = SpliceKit_backgroundRenderValueForKey(bgManager, @"_earliestRunTime");
        if (earliestRunTime) managerStatus[@"earliestRunTime"] = SpliceKit_backgroundRenderJSONValue(earliestRunTime);

        NSOperationQueue *houseKeepingQueue = SpliceKit_backgroundRenderValueForKey(bgManager, @"_houseKeepingOpQueue");
        if (houseKeepingQueue) {
            managerStatus[@"houseKeepingQueue"] = SpliceKit_backgroundRenderDescribeQueue(houseKeepingQueue, houseKeepingQueue.name);
        }

        result[@"manager"] = managerStatus;
    }

    if (rendererManager) {
        NSMutableDictionary *rendererStatus = [NSMutableDictionary dictionary];
        rendererStatus[@"class"] = NSStringFromClass([rendererManager class]) ?: @"";

        SEL gpuCountSel = NSSelectorFromString(@"getGPUCount");
        if ([rendererManager respondsToSelector:gpuCountSel]) {
            rendererStatus[@"gpuCount"] = @(((int (*)(id, SEL))objc_msgSend)(rendererManager, gpuCountSel));
        }

        SEL hasEGPUSel = NSSelectorFromString(@"hasExternalGPU");
        if ([rendererManager respondsToSelector:hasEGPUSel]) {
            rendererStatus[@"hasExternalGPU"] = @(((BOOL (*)(id, SEL))objc_msgSend)(rendererManager, hasEGPUSel));
        }

        result[@"rendererManager"] = rendererStatus;
    }

    result[@"defaults"] = @{
        @"autoRenderDelay": SpliceKit_backgroundRenderJSONValue([defaults objectForKey:@"FFAutoRenderDelay"]),
        @"resourceChoiceMode": SpliceKit_backgroundRenderJSONValue([defaults objectForKey:@"FFPlayerBackgroundRenderResourceChoiceMode"]),
        @"gpuDescriptions": SpliceKit_backgroundRenderJSONValue([defaults objectForKey:@"FFPlayerBackgroundRenderGPUDescriptions"]),
        @"useQOSUtilityForRender": SpliceKit_backgroundRenderJSONValue([defaults objectForKey:@"FFPlayerUseQOSUtilityForRender"]),
    };

    return result;
}

NSDictionary *SpliceKit_handleBackgroundRenderStatus(__unused NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            result = SpliceKit_collectBackgroundRenderStatusOnMainThread();
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason ?: e.description]};
        }
    });
    return result ?: @{@"error": @"Unable to collect background render status"};
}

NSDictionary *SpliceKit_handleBackgroundRenderControl(NSDictionary *params) {
    NSString *action = [params[@"action"] lowercaseString];
    NSNumber *secondsValue = params[@"seconds"];
    if (action.length == 0) {
        return @{@"error": @"'action' parameter required ('hold_off' or 'low_overhead')"};
    }
    if (!secondsValue) {
        return @{@"error": @"'seconds' parameter required (> 0)"};
    }

    double seconds = [secondsValue doubleValue];
    if (seconds <= 0.0) {
        return @{@"error": @"'seconds' must be > 0"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            if ([action isEqualToString:@"hold_off"] || [action isEqualToString:@"holdoff"]) {
                id manager = SpliceKit_backgroundRenderSharedObject(@"FFBackgroundRenderManager", @[@"sharedInstance", @"copySharedInstance"]);
                SEL sel = NSSelectorFromString(@"holdOffBGRenderFor:");
                if (!manager || ![manager respondsToSelector:sel]) {
                    result = @{@"error": @"FFBackgroundRenderManager holdOffBGRenderFor: unavailable"};
                    return;
                }
                ((void (*)(id, SEL, double))objc_msgSend)(manager, sel, seconds);
                result = @{
                    @"status": @"ok",
                    @"action": @"hold_off",
                    @"seconds": @(seconds),
                    @"snapshot": SpliceKit_collectBackgroundRenderStatusOnMainThread(),
                };
                return;
            }

            if ([action isEqualToString:@"low_overhead"] || [action isEqualToString:@"lowoverhead"]) {
                id queue = SpliceKit_backgroundRenderSharedObject(@"FFBackgroundTaskQueue", @[@"sharedInstance", @"sharedQueue"]);
                SEL sel = NSSelectorFromString(@"runLowOverHeadForTime:");
                if (!queue || ![queue respondsToSelector:sel]) {
                    result = @{@"error": @"FFBackgroundTaskQueue runLowOverHeadForTime: unavailable"};
                    return;
                }
                ((void (*)(id, SEL, double))objc_msgSend)(queue, sel, seconds);
                result = @{
                    @"status": @"ok",
                    @"action": @"low_overhead",
                    @"seconds": @(seconds),
                    @"snapshot": SpliceKit_collectBackgroundRenderStatusOnMainThread(),
                };
                return;
            }

            result = @{@"error": [NSString stringWithFormat:
                @"Unknown action '%@'. Valid actions: hold_off, low_overhead", action]};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason ?: e.description]};
        }
    });
    return result ?: @{@"error": @"Unable to control background render state"};
}

NSDictionary *SpliceKit_handleOptionsGet(NSDictionary *params) {
    return @{
        @"effectDragAsAdjustmentClip": @(SpliceKit_isEffectDragAsAdjustmentClipEnabled()),
        @"viewerPinchZoom": @(SpliceKit_isViewerPinchZoomEnabled()),
        @"videoOnlyKeepsAudioDisabled": @(SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled()),
        @"suppressAutoImport": @(SpliceKit_isSuppressAutoImportEnabled()),
        @"springLoadedBlade": @(SpliceKit_isSpringLoadedBladeEnabled()),
        @"lLadder": SpliceKit_getLLadder(),
        @"jLadder": SpliceKit_getJLadder(),
        @"defaultSpatialConformType": SpliceKit_getDefaultSpatialConformType(),
        @"aiEngine": @([SpliceKitCommandPalette sharedPalette].aiEngine),
        @"gemmaModel": [SpliceKitCommandPalette sharedPalette].gemmaModel ?: @"unsloth/gemma-4-E4B-it-UD-MLX-4bit",
        @"sidebarCoalesceLiveScroll": @(SpliceKit_isSidebarCoalesceLiveScrollEnabled()),
        @"timelineOverviewBar": @(SpliceKit_isTimelineOverviewBarEnabled()),
        @"timelinePerformanceMode": @(SpliceKit_isTimelinePerformanceModeEnabled()),
        @"timelineInteractionSuspend": @(SpliceKit_isTimelineInteractionSuspendEnabled()),
        @"timelinePlayheadOverlay": @(SpliceKit_isTimelinePlayheadOverlayEnabled()),
        @"tlkOptimizedReload": @(SpliceKit_isTLKOptimizedReloadEnabled()),
    };
}

NSDictionary *SpliceKit_handleOptionsSet(NSDictionary *params) {
    NSString *option = params[@"option"];
    if (!option) return @{@"error": @"'option' parameter required"};

    if ([option isEqualToString:@"viewerPinchZoom"]) {
        NSNumber *enabled = params[@"enabled"];
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setViewerPinchZoomEnabled([enabled boolValue]);
        return @{@"status": @"ok", @"viewerPinchZoom": @(SpliceKit_isViewerPinchZoomEnabled())};
    } else if ([option isEqualToString:@"effectDragAsAdjustmentClip"]) {
        NSNumber *enabled = params[@"enabled"];
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setEffectDragAsAdjustmentClipEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"effectDragAsAdjustmentClip": @(SpliceKit_isEffectDragAsAdjustmentClipEnabled())};
    } else if ([option isEqualToString:@"videoOnlyKeepsAudioDisabled"]) {
        NSNumber *enabled = params[@"enabled"];
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setVideoOnlyKeepsAudioDisabledEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"videoOnlyKeepsAudioDisabled": @(SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled())};
    } else if ([option isEqualToString:@"suppressAutoImport"]) {
        NSNumber *enabled = params[@"enabled"];
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setSuppressAutoImportEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"suppressAutoImport": @(SpliceKit_isSuppressAutoImportEnabled())};
    } else if ([option isEqualToString:@"springLoadedBlade"]) {
        NSNumber *enabled = params[@"enabled"];
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setSpringLoadedBladeEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"springLoadedBlade": @(SpliceKit_isSpringLoadedBladeEnabled())};
    } else if ([option isEqualToString:@"lLadder"]) {
        NSArray *value = params[@"value"];
        if (!value) return @{@"error": @"'value' parameter required (array of numbers)"};
        SpliceKit_setLLadder(value);
        return @{@"status": @"ok", @"lLadder": SpliceKit_getLLadder()};
    } else if ([option isEqualToString:@"jLadder"]) {
        NSArray *value = params[@"value"];
        if (!value) return @{@"error": @"'value' parameter required (array of numbers)"};
        SpliceKit_setJLadder(value);
        return @{@"status": @"ok", @"jLadder": SpliceKit_getJLadder()};
    } else if ([option isEqualToString:@"defaultSpatialConformType"]) {
        NSString *value = params[@"value"];
        if (!value) {
            // Backward compat: accept enabled bool (true -> "fill", false -> "fit")
            NSNumber *enabled = params[@"enabled"];
            if (enabled) {
                value = [enabled boolValue] ? @"fill" : @"fit";
            } else {
                return @{@"error": @"'value' parameter required (\"fit\", \"fill\", or \"none\")"};
            }
        }
        value = [value lowercaseString];
        if (!([value isEqualToString:@"fit"] || [value isEqualToString:@"fill"] || [value isEqualToString:@"none"])) {
            return @{@"error": [NSString stringWithFormat:
                @"Invalid value '%@'. Must be \"fit\", \"fill\", or \"none\".", value]};
        }
        SpliceKit_setDefaultSpatialConformType(value);
        return @{@"status": @"ok",
                 @"defaultSpatialConformType": SpliceKit_getDefaultSpatialConformType()};
    } else if ([option isEqualToString:@"aiEngine"]) {
        NSNumber *value = params[@"value"];
        if (!value) return @{@"error": @"'value' parameter required (0=Apple Intelligence, 1=Gemma 4)"};
        SpliceKitAIEngine engine = (SpliceKitAIEngine)[value integerValue];
        [SpliceKitCommandPalette sharedPalette].aiEngine = engine;
        [[NSUserDefaults standardUserDefaults] setInteger:engine forKey:@"SpliceKitAIEngine"];
        return @{@"status": @"ok", @"aiEngine": @(engine)};
    } else if ([option isEqualToString:@"gemmaModel"]) {
        NSString *value = params[@"value"];
        if (!value) return @{@"error": @"'value' parameter required (HuggingFace model ID)"};
        [SpliceKitCommandPalette sharedPalette].gemmaModel = value;
        [[NSUserDefaults standardUserDefaults] setObject:value forKey:@"SpliceKitGemmaModel"];
        return @{@"status": @"ok", @"gemmaModel": value};
    } else if ([option isEqualToString:@"sidebarCoalesceLiveScroll"]) {
        NSNumber *enabled = params[@"enabled"];
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setSidebarCoalesceLiveScrollEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"sidebarCoalesceLiveScroll": @(SpliceKit_isSidebarCoalesceLiveScrollEnabled())};
    } else if ([option isEqualToString:@"timelineOverviewBar"]) {
        NSNumber *enabled = params[@"enabled"];
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setTimelineOverviewBarEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"timelineOverviewBar": @(SpliceKit_isTimelineOverviewBarEnabled())};
    } else if ([option isEqualToString:@"timelinePerformanceMode"]) {
        NSNumber *enabled = params[@"enabled"];
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setTimelinePerformanceModeEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"timelinePerformanceMode": @(SpliceKit_isTimelinePerformanceModeEnabled()),
                 @"timelineInteractionSuspend": @(SpliceKit_isTimelineInteractionSuspendEnabled()),
                 @"timelinePlayheadOverlay": @(SpliceKit_isTimelinePlayheadOverlayEnabled()),
                 @"tlkOptimizedReload": @(SpliceKit_isTLKOptimizedReloadEnabled())};
    } else if ([option isEqualToString:@"timelineInteractionSuspend"]) {
        NSNumber *enabled = params[@"enabled"];
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setTimelineInteractionSuspendEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"timelineInteractionSuspend": @(SpliceKit_isTimelineInteractionSuspendEnabled())};
    } else if ([option isEqualToString:@"timelinePlayheadOverlay"]) {
        NSNumber *enabled = params[@"enabled"];
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setTimelinePlayheadOverlayEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"timelinePlayheadOverlay": @(SpliceKit_isTimelinePlayheadOverlayEnabled())};
    } else if ([option isEqualToString:@"tlkOptimizedReload"]) {
        NSNumber *enabled = params[@"enabled"];
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setTLKOptimizedReloadEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"tlkOptimizedReload": @(SpliceKit_isTLKOptimizedReloadEnabled())};
    }

    return @{@"error": [NSString stringWithFormat:@"Unknown option: %@", option]};
}

#pragma mark - Capture Viewer Screenshot
static NSView *SpliceKit_findPlayerViewForCapture(NSWindow *mainWindow,
                                                  NSString *requestedViewer,
                                                  NSMutableDictionary *debugInfo) {
    Class playerViewClass = objc_getClass("FFPlayerView");
    if (!playerViewClass || !mainWindow.contentView) return nil;

    NSString *viewer = [requestedViewer isKindOfClass:[NSString class]]
        ? requestedViewer.lowercaseString
        : @"largest";
    BOOL wants360 = [viewer isEqualToString:@"360"] || [viewer isEqualToString:@"native360"];
    BOOL wantsNormal = [viewer isEqualToString:@"normal"] || [viewer isEqualToString:@"flat"];

    if (wants360 || wantsNormal) {
        @try {
            id editorContainer = SpliceKit_getEditorContainer();
            SEL targetModulesSel = NSSelectorFromString(@"targetModules");
            SEL playerModulesSel = NSSelectorFromString(@"playerModules");
            SEL videoModuleSel = NSSelectorFromString(@"videoModule");
            SEL playerViewSel = NSSelectorFromString(@"playerView");
            SEL is360ViewerSel = NSSelectorFromString(@"is360Viewer");

            id targetModules = (editorContainer && [editorContainer respondsToSelector:targetModulesSel])
                ? ((id (*)(id, SEL))objc_msgSend)(editorContainer, targetModulesSel)
                : nil;

            if ([targetModules isKindOfClass:[NSArray class]]) {
                for (id module in (NSArray *)targetModules) {
                    if (![module respondsToSelector:playerModulesSel]) continue;
                    id playerModules = ((id (*)(id, SEL))objc_msgSend)(module, playerModulesSel);
                    if (![playerModules isKindOfClass:[NSArray class]]) continue;

                    for (id playerModule in (NSArray *)playerModules) {
                        id videoModule = ([playerModule respondsToSelector:videoModuleSel])
                            ? ((id (*)(id, SEL))objc_msgSend)(playerModule, videoModuleSel)
                            : nil;
                        if (!videoModule || ![videoModule respondsToSelector:is360ViewerSel]) continue;

                        BOOL is360Viewer = ((BOOL (*)(id, SEL))objc_msgSend)(videoModule, is360ViewerSel);
                        if ((wants360 && !is360Viewer) || (wantsNormal && is360Viewer)) continue;

                        NSView *playerView = nil;
                        if ([videoModule respondsToSelector:playerViewSel]) {
                            playerView = ((id (*)(id, SEL))objc_msgSend)(videoModule, playerViewSel);
                        }
                        if (!playerView && [playerModule respondsToSelector:playerViewSel]) {
                            playerView = ((id (*)(id, SEL))objc_msgSend)(playerModule, playerViewSel);
                        }
                        if (![playerView isKindOfClass:playerViewClass] || playerView.window != mainWindow) {
                            continue;
                        }

                        if (debugInfo) {
                            debugInfo[@"selectedViewer"] = wants360 ? @"360" : @"normal";
                            debugInfo[@"selectedViewClass"] = NSStringFromClass(playerView.class) ?: @"";
                            debugInfo[@"selectedVideoClass"] = NSStringFromClass([videoModule class]) ?: @"";
                        }
                        return playerView;
                    }
                }
            }
        } @catch (NSException *exception) {
            if (debugInfo) {
                debugInfo[@"selectorError"] = exception.reason ?: exception.name ?: @"unknown exception";
            }
        }

        if (debugInfo) debugInfo[@"selectedViewer"] = @"notFound";
        return nil;
    }

    NSView *largestPlayerView = nil;
    CGFloat largestArea = 0;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:mainWindow.contentView];
    for (NSUInteger i = 0; i < queue.count; i++) {
        NSView *view = queue[i];
        if ([view isKindOfClass:playerViewClass]) {
            CGFloat area = view.bounds.size.width * view.bounds.size.height;
            if (area > largestArea) {
                largestArea = area;
                largestPlayerView = view;
            }
        }
        NSArray *subs = [view subviews];
        if (subs) [queue addObjectsFromArray:subs];
    }
    if (debugInfo) debugInfo[@"selectedViewer"] = @"largest";
    return largestPlayerView;
}

static NSView *SpliceKit_findTimelineViewForCapture(NSWindow *window) {
    Class timelineClass = Nil;
    id module = SpliceKit_getActiveTimelineModule();
    if ([module respondsToSelector:@selector(timelineView)]) {
        id view = ((id (*)(id, SEL))objc_msgSend)(module, @selector(timelineView));
        timelineClass = [view class];
    }
    if (!timelineClass) timelineClass = objc_getClass("TLKTimelineView");
    if (!timelineClass || !window.contentView) return nil;

    NSView *largest = nil;
    CGFloat largestArea = 0;
    NSMutableArray<NSView *> *queue = [NSMutableArray arrayWithObject:window.contentView];
    for (NSUInteger i = 0; i < queue.count; i++) {
        NSView *view = queue[i];
        if ([view isKindOfClass:timelineClass]) {
            CGFloat area = view.bounds.size.width * view.bounds.size.height;
            if (area > largestArea) {
                largestArea = area;
                largest = view;
            }
        }
        [queue addObjectsFromArray:view.subviews];
    }
    return largest;
}

static NSView *SpliceKit_findInspectorViewForCapture(NSWindow *window, id requestedClass,
                                                    NSString **matchedClassName) {
    if (!window.contentView) return nil;
    NSMutableArray<Class> *classes = [NSMutableArray array];
    if ([requestedClass isKindOfClass:[NSString class]] && [requestedClass length] > 0) {
        Class cls = objc_getClass([requestedClass UTF8String]);
        if (cls) [classes addObject:cls];
    }
    for (NSString *name in @[@"_FFInspectorContainerView", @"_FFInspectorContainerStackView",
          @"PEInspectorContainerBackgroundView", @"LKFlippedInspectorView", @"FFInspectorRootStackView",
          @"FFInspectorRootOutlineView", @"FFInspectorOutlineView", @"FFInspectorControllerView"]) {
        Class cls = objc_getClass(name.UTF8String);
        if (cls) [classes addObject:cls];
    }
    if (classes.count == 0) return nil;

    // Choose the highest-priority class with a qualifying view; within that
    // class use the tallest view, preserving breadth-first order for ties.
    CGFloat rightThresholdX = window.frame.size.width * 0.55;
    CGFloat bestHeight = 0;
    NSUInteger bestClass = classes.count;
    NSView *bestView = nil;
    NSMutableArray<NSView *> *queue = [NSMutableArray arrayWithObject:window.contentView];
    for (NSUInteger i = 0; i < queue.count; i++) {
        NSView *view = queue[i];
        if (view.bounds.size.width >= 200 && view.bounds.size.height >= 150 && !view.isHidden) {
            for (NSUInteger candidate = 0; candidate <= bestClass && candidate < classes.count; candidate++) {
                if (![view isKindOfClass:classes[candidate]]) continue;
                NSRect frame = [view convertRect:view.bounds toView:nil];
                if (frame.origin.x >= rightThresholdX &&
                    (candidate < bestClass || frame.size.height > bestHeight)) {
                    bestView = view;
                    bestHeight = frame.size.height;
                    bestClass = candidate;
                }
                break;
            }
        }
        [queue addObjectsFromArray:view.subviews];
    }
    if (bestView) *matchedClassName = NSStringFromClass(classes[bestClass]);
    return bestView;
}

typedef NS_ENUM(NSUInteger, SpliceKit_CaptureKind) {
    SpliceKit_CaptureViewer,
    SpliceKit_CaptureTimeline,
    SpliceKit_CaptureInspector,
};

static NSDictionary *SpliceKit_captureWindowRegion(NSDictionary *params, NSString *defaultPath,
                                                   SpliceKit_CaptureKind kind) {
    NSString *outputPath = params[@"path"] ?: defaultPath;
    __block CGImageRef image = NULL;
    __block CGRect cropRect = CGRectNull;
    __block NSString *matchedClass = nil;
    __block NSMutableDictionary *captureDebug = nil;
    __block NSDictionary *error = nil;

    @try {
        SpliceKit_executeOnMainThread(^{
            @try {
                NSWindow *window = NSApp.mainWindow;
                if (!window) {
                    for (NSWindow *candidate in NSApp.windows) {
                        if (candidate.isVisible && (!window || candidate.frame.size.width > window.frame.size.width)) {
                            window = candidate;
                        }
                    }
                }
                if (!window) {
                    error = @{@"error": @"No visible FCP window found"};
                    return;
                }

                NSView *target = nil;
                switch (kind) {
                    case SpliceKit_CaptureViewer: {
                        NSString *requestedViewer = params[@"viewer"] ?: params[@"which"];
                        captureDebug = [NSMutableDictionary dictionary];
                        target = SpliceKit_findPlayerViewForCapture(window, requestedViewer, captureDebug);
                        if (requestedViewer && !target) {
                            error = @{@"error": [NSString stringWithFormat:@"No %@ viewer FFPlayerView found", requestedViewer],
                                      @"capture": captureDebug};
                            return;
                        }
                        break;
                    }
                    case SpliceKit_CaptureTimeline:
                        target = SpliceKit_findTimelineViewForCapture(window);
                        break;
                    case SpliceKit_CaptureInspector: {
                        NSString *name = nil;
                        target = SpliceKit_findInspectorViewForCapture(window, params[@"class_name"], &name);
                        matchedClass = name;
                        break;
                    }
                }

                // Capture the same full window surface to preserve GPU/Metal pixels and
                // the existing fallback when there is no matching subview.
                image = CGWindowListCreateImage(CGRectNull, kCGWindowListOptionIncludingWindow,
                    (CGWindowID)window.windowNumber, kCGWindowImageBoundsIgnoreFraming | kCGWindowImageNominalResolution);
                if (!image) {
                    error = @{@"error": @"CGWindowListCreateImage returned nil — screen recording permission may be needed"};
                    return;
                }
                if (target) {
                    NSRect frame = [target convertRect:target.bounds toView:nil];
                    NSSize windowSize = window.frame.size;
                    CGFloat sx = (CGFloat)CGImageGetWidth(image) / windowSize.width;
                    CGFloat sy = (CGFloat)CGImageGetHeight(image) / windowSize.height;
                    cropRect = CGRectMake(frame.origin.x * sx, (windowSize.height - NSMaxY(frame)) * sy,
                                          frame.size.width * sx, frame.size.height * sy);
                }
            } @catch (NSException *e) {
                error = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
            }
        });
        if (error) return error;

        // For RPC callers, crop, encode and write on the client thread, not
        // while holding FCP's main thread.
        CGImageRef croppedImage = CGRectIsNull(cropRect) ? NULL : CGImageCreateWithImageInRect(image, cropRect);
        int width = (int)CGImageGetWidth(croppedImage ?: image);
        int height = (int)CGImageGetHeight(croppedImage ?: image);
        BOOL cropped = croppedImage != NULL;
        NSData *pngData = nil;
        @try {
            if (croppedImage) {
                NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:croppedImage];
                pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            }
        } @finally {
            if (croppedImage) CGImageRelease(croppedImage);
        }
        if (!pngData) {
            NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
            pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        }
        if (!pngData) return @{@"error": @"Failed to generate PNG data"};
        if (![pngData writeToFile:outputPath atomically:YES]) {
            return @{@"error": [NSString stringWithFormat:@"Failed to write to %@", outputPath]};
        }

        NSMutableDictionary *result = [@{
            @"status": @"ok", @"path": outputPath, @"width": @(width), @"height": @(height),
            @"bytes": @(pngData.length), @"cropped": @(cropped)
        } mutableCopy];
        if (captureDebug) result[@"capture"] = captureDebug;
        if (matchedClass) result[@"matchedClass"] = matchedClass;
        return result;
    } @catch (NSException *e) {
        return @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
    } @finally {
        if (image) CGImageRelease(image);
    }
}

NSDictionary *SpliceKit_handleCaptureViewer(NSDictionary *params) {
    return SpliceKit_captureWindowRegion(params, @"/tmp/splicekit_viewer.png", SpliceKit_CaptureViewer);
}

NSDictionary *SpliceKit_handleCaptureTimeline(NSDictionary *params) {
    return SpliceKit_captureWindowRegion(params, @"/tmp/splicekit_timeline.png", SpliceKit_CaptureTimeline);
}

NSDictionary *SpliceKit_handleCaptureInspector(NSDictionary *params) {
    return SpliceKit_captureWindowRegion(params, @"/tmp/splicekit_inspector.png", SpliceKit_CaptureInspector);
}

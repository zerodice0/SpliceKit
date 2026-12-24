//
//  SpliceKitMachOExportDebugConfig.m
//  Reads and changes debug preferences, applies presets, and monitors frame rates.
//

#import "SpliceKitServerInternal.h"
#import <math.h>

NSDictionary *SpliceKit_handleDebugGetConfig(NSDictionary *params) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    // 1) TLK debug flags
    NSMutableDictionary *tlkFlags = [NSMutableDictionary dictionary];
    for (NSString *key in SpliceKit_tlkDebugKeys()) {
        tlkFlags[key] = @([defaults boolForKey:key]);
    }

    // 2) CFPreferences debug flags
    NSMutableDictionary *cfFlags = [NSMutableDictionary dictionary];
    NSDictionary *cfKeys = SpliceKit_cfprefsDebugKeys();
    for (NSString *key in cfKeys) {
        Boolean exists = false;
        if ([cfKeys[key] isEqualToString:@"int"]) {
            CFIndex val = CFPreferencesGetAppIntegerValue(
                (__bridge CFStringRef)key, kCFPreferencesCurrentApplication, &exists);
            cfFlags[key] = exists ? @(val) : @"<not set>";
        } else {
            Boolean val = CFPreferencesGetAppBooleanValue(
                (__bridge CFStringRef)key, kCFPreferencesCurrentApplication, &exists);
            cfFlags[key] = exists ? @(val) : @"<not set>";
        }
    }

    // 3) ProAppSupport log settings (via UserDefaults keys LogLevel, LogUI, LogThread, LogCategory)
    NSMutableDictionary *logSettings = [NSMutableDictionary dictionary];
    id logLevelVal = [defaults objectForKey:@"LogLevel"];
    if (logLevelVal) {
        NSInteger level = [logLevelVal integerValue];
        NSArray *names = SpliceKit_logLevelNames();
        logSettings[@"LogLevel"] = (level >= 0 && level < (NSInteger)names.count)
            ? names[level] : [NSString stringWithFormat:@"%ld", (long)level];
    } else {
        logSettings[@"LogLevel"] = @"<not set>";
    }
    logSettings[@"LogUI"] = [defaults objectForKey:@"LogUI"] ? @([defaults boolForKey:@"LogUI"]) : @"<not set>";
    logSettings[@"LogThread"] = [defaults objectForKey:@"LogThread"] ? @([defaults boolForKey:@"LogThread"]) : @"<not set>";
    id logCatVal = [defaults objectForKey:@"LogCategory"];
    if (logCatVal) {
        logSettings[@"LogCategory"] = logCatVal;
    } else {
        logSettings[@"LogCategory"] = @"<not set>";
    }

    // 4) Additional FCP defaults
    NSMutableDictionary *fcpFlags = [NSMutableDictionary dictionary];
    NSArray *fcpKeys = @[@"FFDontCoalesceGaps", @"FFDisableSnapping", @"FFDisableSkimming"];
    for (NSString *key in fcpKeys) {
        id val = [defaults objectForKey:key];
        fcpFlags[key] = val ? @([defaults boolForKey:key]) : @"<not set>";
    }

    return @{
        @"timeline_debug": tlkFlags,
        @"cfpreferences_debug": cfFlags,
        @"proapp_log": logSettings,
        @"fcp_flags": fcpFlags,
        @"available_log_levels": SpliceKit_logLevelNames(),
        @"available_log_categories": SpliceKit_logCategoryNames(),
    };
}

NSDictionary *SpliceKit_handleDebugSetConfig(NSDictionary *params) {
    NSString *key = params[@"key"];
    id value = params[@"value"];

    if (!key) {
        return @{@"error": @"'key' parameter required"};
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    // Check if it's a TLK key
    NSArray *tlkKeys = SpliceKit_tlkDebugKeys();
    if ([tlkKeys containsObject:key]) {
        BOOL boolVal = [value boolValue];
        [defaults setBool:boolVal forKey:key];
        [defaults synchronize];

        // Reload TLK settings live
        Class tlkClass = NSClassFromString(@"TLKUserDefaults");
        if (tlkClass && [tlkClass respondsToSelector:NSSelectorFromString(@"_loadUserDefaults")]) {
            ((void (*)(id, SEL))objc_msgSend)(tlkClass, NSSelectorFromString(@"_loadUserDefaults"));
        }

        return @{@"status": @"ok", @"key": key, @"value": @(boolVal), @"type": @"tlk_debug",
                 @"note": @"TLKUserDefaults reloaded"};
    }

    // Check if it's a CFPreferences key
    NSDictionary *cfKeys = SpliceKit_cfprefsDebugKeys();
    if (cfKeys[key]) {
        if ([cfKeys[key] isEqualToString:@"int"]) {
            CFPreferencesSetAppValue(
                (__bridge CFStringRef)key,
                (__bridge CFPropertyListRef)@([value integerValue]),
                kCFPreferencesCurrentApplication);
        } else {
            CFPreferencesSetAppValue(
                (__bridge CFStringRef)key,
                (__bridge CFPropertyListRef)@([value boolValue]),
                kCFPreferencesCurrentApplication);
        }
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
        return @{@"status": @"ok", @"key": key, @"value": value, @"type": @"cfpreferences",
                 @"note": @"CFPreferences set (may need restart for some flags)"};
    }

    // Check if it's a ProAppSupport log key
    if ([key isEqualToString:@"LogLevel"]) {
        NSArray *names = SpliceKit_logLevelNames();
        NSInteger level = -1;
        if ([value isKindOfClass:[NSString class]]) {
            level = [names indexOfObject:[value lowercaseString]];
            if (level == NSNotFound) level = -1;
        } else {
            level = [value integerValue];
        }
        if (level < 0 || level >= (NSInteger)names.count) {
            return @{@"error": [NSString stringWithFormat:@"Invalid log level. Use one of: %@",
                                [names componentsJoinedByString:@", "]]};
        }
        [defaults setInteger:level forKey:@"LogLevel"];
        [defaults synchronize];
        return @{@"status": @"ok", @"key": @"LogLevel", @"value": names[level],
                 @"rawValue": @(level), @"type": @"proapp_log"};
    }

    if ([key isEqualToString:@"LogUI"]) {
        BOOL boolVal = [value boolValue];
        [defaults setBool:boolVal forKey:@"LogUI"];
        [defaults synchronize];
        SpliceKit_executeOnMainThread(^{
            if (boolVal) [[SpliceKitLogPanel sharedPanel] showPanel];
            else [[SpliceKitLogPanel sharedPanel] hidePanel];
        });
        return @{@"status": @"ok", @"key": @"LogUI", @"value": @(boolVal), @"type": @"proapp_log"};
    }

    if ([key isEqualToString:@"LogThread"]) {
        BOOL boolVal = [value boolValue];
        [defaults setBool:boolVal forKey:@"LogThread"];
        [defaults synchronize];
        return @{@"status": @"ok", @"key": @"LogThread", @"value": @(boolVal), @"type": @"proapp_log"};
    }

    if ([key isEqualToString:@"LogCategory"]) {
        [defaults setObject:value forKey:@"LogCategory"];
        [defaults synchronize];
        return @{@"status": @"ok", @"key": @"LogCategory", @"value": value, @"type": @"proapp_log"};
    }

    // FCP flags
    NSArray *fcpKeys = @[@"FFDontCoalesceGaps", @"FFDisableSnapping", @"FFDisableSkimming"];
    if ([fcpKeys containsObject:key]) {
        BOOL boolVal = [value boolValue];
        [defaults setBool:boolVal forKey:key];
        [defaults synchronize];
        return @{@"status": @"ok", @"key": key, @"value": @(boolVal), @"type": @"fcp_flag"};
    }

    // Allow setting arbitrary keys as a fallback
    if ([value isKindOfClass:[NSNumber class]]) {
        [defaults setObject:value forKey:key];
    } else {
        [defaults setBool:[value boolValue] forKey:key];
    }
    [defaults synchronize];
    return @{@"status": @"ok", @"key": key, @"value": value, @"type": @"custom",
             @"note": @"Set as custom UserDefaults key"};
}

NSDictionary *SpliceKit_handleDebugResetConfig(NSDictionary *params) {
    NSString *scope = params[@"scope"] ?: @"all";
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableArray *removedKeys = [NSMutableArray array];

    if ([scope isEqualToString:@"tlk"] || [scope isEqualToString:@"all"]) {
        for (NSString *key in SpliceKit_tlkDebugKeys()) {
            [defaults removeObjectForKey:key];
            [removedKeys addObject:key];
        }
        // Reload TLK
        Class tlkClass = NSClassFromString(@"TLKUserDefaults");
        if (tlkClass && [tlkClass respondsToSelector:NSSelectorFromString(@"_loadUserDefaults")]) {
            ((void (*)(id, SEL))objc_msgSend)(tlkClass, NSSelectorFromString(@"_loadUserDefaults"));
        }
    }

    if ([scope isEqualToString:@"cfprefs"] || [scope isEqualToString:@"all"]) {
        for (NSString *key in SpliceKit_cfprefsDebugKeys()) {
            CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, kCFPreferencesCurrentApplication);
            [removedKeys addObject:key];
        }
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
    }

    if ([scope isEqualToString:@"log"] || [scope isEqualToString:@"all"]) {
        for (NSString *key in @[@"LogLevel", @"LogUI", @"LogThread", @"LogCategory"]) {
            [defaults removeObjectForKey:key];
            [removedKeys addObject:key];
        }
        SpliceKit_executeOnMainThread(^{
            [[SpliceKitLogPanel sharedPanel] hidePanel];
        });
    }

    [defaults synchronize];
    return @{@"status": @"ok", @"scope": scope, @"removedKeys": removedKeys,
             @"count": @(removedKeys.count)};
}

// The timeline view observes these defaults and reloads synchronously on the thread
// that changes them. Off the main thread that deadlocks with model writes, and leaves
// a CATransaction that lays the timeline out when the worker thread exits.
NSDictionary *SpliceKit_changeDebugDefaults(NSDictionary *(*handler)(NSDictionary *),
                                                   NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{ result = handler(params); });
    return result;
}

// Framerate monitor state
static id sFramerateMonitor = nil;

NSDictionary *SpliceKit_handleDebugStartFramerateMonitor(NSDictionary *params) {
    NSNumber *number = SpliceKit_jsonNumber(params[@"interval"]);
    float interval = number.floatValue;
    if (params[@"interval"] && (!number || !isfinite(interval))) {
        return @{@"error": @"interval must be a finite number"};
    }
    if (interval <= 0) interval = 2.0;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        Class hmdClass = NSClassFromString(@"HMDFramerate");
        if (!hmdClass) {
            result = @{@"error": @"HMDFramerate class not found"};
            return;
        }

        if (sFramerateMonitor) {
            // Stop existing monitor first
            if ([sFramerateMonitor respondsToSelector:NSSelectorFromString(@"stopLogging")]) {
                ((void (*)(id, SEL))objc_msgSend)(sFramerateMonitor, NSSelectorFromString(@"stopLogging"));
            }
            sFramerateMonitor = nil;
        }

        sFramerateMonitor = [[hmdClass alloc] init];
        if (!sFramerateMonitor) {
            result = @{@"error": @"Failed to create HMDFramerate instance"};
            return;
        }

        SEL startSel = NSSelectorFromString(@"startLogging:");
        if ([sFramerateMonitor respondsToSelector:startSel]) {
            ((void (*)(id, SEL, float))objc_msgSend)(sFramerateMonitor, startSel, interval);
            result = @{@"status": @"ok", @"interval": @(interval),
                       @"message": [NSString stringWithFormat:
                                    @"Framerate monitor started (%.1fs interval). Output goes to Console.app / system log.",
                                    interval]};
        } else {
            result = @{@"error": @"HMDFramerate does not respond to startLogging:"};
            sFramerateMonitor = nil;
        }
    });
    return result ?: @{@"error": @"Failed to start framerate monitor"};
}

NSDictionary *SpliceKit_handleDebugStopFramerateMonitor(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        if (!sFramerateMonitor) {
            result = @{@"status": @"ok", @"message": @"No framerate monitor running"};
            return;
        }
        if ([sFramerateMonitor respondsToSelector:NSSelectorFromString(@"stopLogging")]) {
            ((void (*)(id, SEL))objc_msgSend)(sFramerateMonitor, NSSelectorFromString(@"stopLogging"));
        }
        sFramerateMonitor = nil;
        result = @{@"status": @"ok", @"message": @"Framerate monitor stopped"};
    });
    return result ?: @{@"error": @"Failed to stop framerate monitor"};
}

NSDictionary *SpliceKit_handleDebugEnablePreset(NSDictionary *params) {
    NSString *preset = params[@"preset"];
    if (!preset) {
        return @{@"error": @"'preset' parameter required",
                 @"available": @[@"timeline_visual", @"timeline_logging",
                                 @"performance", @"render_debug", @"verbose_logging", @"all_off"]};
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableArray *changed = [NSMutableArray array];

    void (^setKey)(NSString *, BOOL) = ^(NSString *key, BOOL val) {
        [defaults setBool:val forKey:key];
        [changed addObject:@{@"key": key, @"value": @(val)}];
    };

    if ([preset isEqualToString:@"timeline_visual"]) {
        setKey(@"TLKShowItemLaneIndex", YES);
        setKey(@"TLKShowMisalignedEdges", YES);
        setKey(@"TLKShowRenderBar", YES);
        setKey(@"TLKShowHiddenGapItems", YES);
        setKey(@"TLKShowInvalidLayoutRects", YES);
        setKey(@"TLKDebugColorChangedObjects", YES);
    } else if ([preset isEqualToString:@"timeline_logging"]) {
        setKey(@"TLKLogVisibleLayerChanges", YES);
        setKey(@"TLKLogParts", YES);
        setKey(@"TLKLogReloadRequests", YES);
        setKey(@"TLKLogRecyclingLayerChanges", YES);
        setKey(@"TLKLogVisibleRectChanges", YES);
        setKey(@"TLKLogSegmentationStatistics", YES);
    } else if ([preset isEqualToString:@"performance"]) {
        setKey(@"TLKPerformanceMonitorEnabled", YES);
        [defaults setInteger:2 forKey:@"VideoDecoderLogLevelInNLE"];
        [changed addObject:@{@"key": @"VideoDecoderLogLevelInNLE", @"value": @2}];
        [defaults setInteger:2 forKey:@"FrameDropLogLevel"];
        [changed addObject:@{@"key": @"FrameDropLogLevel", @"value": @2}];
    } else if ([preset isEqualToString:@"render_debug"]) {
        setKey(@"DebugKeyItemVideoFilmstripsDisabled", YES);
        setKey(@"DebugKeyItemBackgroundDisabled", YES);
        setKey(@"DebugKeyItemAudioWaveformsDisabled", YES);
        setKey(@"TLKDisableItemContents", YES);
        setKey(@"GPU_LOGGING", YES);
    } else if ([preset isEqualToString:@"verbose_logging"]) {
        [defaults setInteger:0 forKey:@"LogLevel"]; // trace
        [changed addObject:@{@"key": @"LogLevel", @"value": @"trace"}];
        setKey(@"LogUI", YES);
        setKey(@"LogThread", YES);
        setKey(@"EnableScheduledReadAudioLogging", YES);
    } else if ([preset isEqualToString:@"all_off"]) {
        // Turn off all TLK visual/logging flags
        for (NSString *key in SpliceKit_tlkDebugKeys()) {
            [defaults removeObjectForKey:key];
            [changed addObject:@{@"key": key, @"value": @"removed"}];
        }
        // Reset CFPreferences
        for (NSString *key in SpliceKit_cfprefsDebugKeys()) {
            CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, kCFPreferencesCurrentApplication);
            [changed addObject:@{@"key": key, @"value": @"removed"}];
        }
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
        // Reset log settings
        for (NSString *key in @[@"LogLevel", @"LogUI", @"LogThread", @"LogCategory"]) {
            [defaults removeObjectForKey:key];
            [changed addObject:@{@"key": key, @"value": @"removed"}];
        }
        SpliceKit_executeOnMainThread(^{
            [[SpliceKitLogPanel sharedPanel] hidePanel];
        });
    } else {
        return @{@"error": [NSString stringWithFormat:@"Unknown preset: %@", preset],
                 @"available": @[@"timeline_visual", @"timeline_logging",
                                 @"performance", @"render_debug", @"verbose_logging", @"all_off"]};
    }

    [defaults synchronize];
    if ([[defaults objectForKey:@"LogUI"] boolValue]) {
        SpliceKit_executeOnMainThread(^{
            [[SpliceKitLogPanel sharedPanel] showPanel];
        });
    }

    // Reload TLK
    Class tlkClass = NSClassFromString(@"TLKUserDefaults");
    if (tlkClass && [tlkClass respondsToSelector:NSSelectorFromString(@"_loadUserDefaults")]) {
        ((void (*)(id, SEL))objc_msgSend)(tlkClass, NSSelectorFromString(@"_loadUserDefaults"));
    }

    return @{@"status": @"ok", @"preset": preset, @"changed": changed, @"count": @(changed.count)};
}

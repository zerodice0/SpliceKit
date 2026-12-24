//
//  SpliceKitViewerOptions.m
//  Reads and updates SpliceKit options through RPC.
//

#import "SpliceKitServerInternal.h"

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

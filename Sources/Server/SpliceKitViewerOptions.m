//
//  SpliceKitViewerOptions.m
//  Reads and updates SpliceKit options through RPC.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitPlaybackRPCSpeed.h"
#import "../SpliceKitTimelineRefresh.h"

static NSDictionary *SpliceKit_optionsSnapshot(void) {
    SpliceKitCommandPalette *palette = [SpliceKitCommandPalette sharedPalette];
    return @{
        @"effectDragAsAdjustmentClip": @(SpliceKit_isEffectDragAsAdjustmentClipEnabled()),
        @"viewerPinchZoom": @(SpliceKit_isViewerPinchZoomEnabled()),
        @"videoOnlyKeepsAudioDisabled": @(SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled()),
        @"suppressAutoImport": @(SpliceKit_isSuppressAutoImportEnabled()),
        @"springLoadedBlade": @(SpliceKit_isSpringLoadedBladeEnabled()),
        @"lLadder": SpliceKit_getLLadder(),
        @"jLadder": SpliceKit_getJLadder(),
        @"defaultSpatialConformType": SpliceKit_getDefaultSpatialConformType(),
        @"aiEngine": @(palette.aiEngine),
        @"gemmaModel": SpliceKit_jsonString(palette.gemmaModel) ?: @"unsloth/gemma-4-E4B-it-UD-MLX-4bit",
        @"sidebarCoalesceLiveScroll": @(SpliceKit_isSidebarCoalesceLiveScrollEnabled()),
        @"fastTimelineRefresh": @(SpliceKit_isFastTimelineRefreshEnabled()),
        @"timelineOverviewBar": @(SpliceKit_isTimelineOverviewBarEnabled()),
        @"timelinePerformanceMode": @(SpliceKit_isTimelinePerformanceModeEnabled()),
        @"timelineInteractionSuspend": @(SpliceKit_isTimelineInteractionSuspendEnabled()),
        @"timelinePlayheadOverlay": @(SpliceKit_isTimelinePlayheadOverlayEnabled()),
        @"tlkOptimizedReload": @(SpliceKit_isTLKOptimizedReloadEnabled()),
    };
}

NSDictionary *SpliceKit_handleOptionsGet(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{ result = SpliceKit_optionsSnapshot(); });
    return result ?: @{@"error": @"Could not read options"};
}

static NSDictionary *SpliceKit_setOption(NSDictionary *params) {
    NSString *option = SpliceKit_jsonString(params[@"option"]);
    if (!option.length) return @{@"error": @"'option' parameter required"};
    NSNumber *enabled = SpliceKit_jsonNumber(params[@"enabled"]);

    if ([option isEqualToString:@"viewerPinchZoom"]) {
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setViewerPinchZoomEnabled([enabled boolValue]);
        return @{@"status": @"ok", @"viewerPinchZoom": @(SpliceKit_isViewerPinchZoomEnabled())};
    } else if ([option isEqualToString:@"effectDragAsAdjustmentClip"]) {
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setEffectDragAsAdjustmentClipEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"effectDragAsAdjustmentClip": @(SpliceKit_isEffectDragAsAdjustmentClipEnabled())};
    } else if ([option isEqualToString:@"videoOnlyKeepsAudioDisabled"]) {
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setVideoOnlyKeepsAudioDisabledEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"videoOnlyKeepsAudioDisabled": @(SpliceKit_isVideoOnlyKeepsAudioDisabledEnabled())};
    } else if ([option isEqualToString:@"suppressAutoImport"]) {
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setSuppressAutoImportEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"suppressAutoImport": @(SpliceKit_isSuppressAutoImportEnabled())};
    } else if ([option isEqualToString:@"springLoadedBlade"]) {
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setSpringLoadedBladeEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"springLoadedBlade": @(SpliceKit_isSpringLoadedBladeEnabled())};
    } else if ([option isEqualToString:@"lLadder"] || [option isEqualToString:@"jLadder"]) {
        NSArray *speeds = SpliceKit_storePlaybackLadder([option isEqualToString:@"lLadder"], params[@"value"]);
        if (!speeds) return @{@"error": @"'value' must be a nonempty array of finite positive playback speeds"};
        return @{@"status": @"ok", option: speeds};
    } else if ([option isEqualToString:@"defaultSpatialConformType"]) {
        NSString *value = SpliceKit_jsonString(params[@"value"]);
        if (!params[@"value"] && enabled) value = enabled.boolValue ? @"fill" : @"fit";
        if (!value) return @{@"error": @"'value' parameter required (\"fit\", \"fill\", or \"none\")"};
        value = [value lowercaseString];
        if (!([value isEqualToString:@"fit"] || [value isEqualToString:@"fill"] || [value isEqualToString:@"none"])) {
            return @{@"error": [NSString stringWithFormat:
                @"Invalid value '%@'. Must be \"fit\", \"fill\", or \"none\".", value]};
        }
        SpliceKit_setDefaultSpatialConformType(value);
        return @{@"status": @"ok",
                 @"defaultSpatialConformType": SpliceKit_getDefaultSpatialConformType()};
    } else if ([option isEqualToString:@"aiEngine"]) {
        NSNumber *value = SpliceKit_jsonNumber(params[@"value"]);
        if (!value || (value.doubleValue != SpliceKitAIEngineAppleIntelligence &&
                       value.doubleValue != SpliceKitAIEngineGemma4 &&
                       value.doubleValue != SpliceKitAIEngineAppleAgentic)) {
            return @{@"error": @"'value' must identify a supported AI engine"};
        }
        SpliceKitAIEngine engine = (SpliceKitAIEngine)[value integerValue];
        [SpliceKitCommandPalette sharedPalette].aiEngine = engine;
        [[NSUserDefaults standardUserDefaults] setInteger:engine forKey:@"SpliceKitAIEngine"];
        return @{@"status": @"ok", @"aiEngine": @(engine)};
    } else if ([option isEqualToString:@"gemmaModel"]) {
        NSString *value = SpliceKit_jsonString(params[@"value"]);
        if (!value.length) return @{@"error": @"'value' parameter required (HuggingFace model ID)"};
        [SpliceKitCommandPalette sharedPalette].gemmaModel = value;
        [[NSUserDefaults standardUserDefaults] setObject:value forKey:@"SpliceKitGemmaModel"];
        return @{@"status": @"ok", @"gemmaModel": value};
    } else if ([option isEqualToString:@"sidebarCoalesceLiveScroll"]) {
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setSidebarCoalesceLiveScrollEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"sidebarCoalesceLiveScroll": @(SpliceKit_isSidebarCoalesceLiveScrollEnabled())};
    } else if ([option isEqualToString:@"fastTimelineRefresh"]) {
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setFastTimelineRefreshEnabled([enabled boolValue]);
        return @{@"status": @"ok", @"fastTimelineRefresh": @(SpliceKit_isFastTimelineRefreshEnabled())};
    } else if ([option isEqualToString:@"timelineOverviewBar"]) {
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setTimelineOverviewBarEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"timelineOverviewBar": @(SpliceKit_isTimelineOverviewBarEnabled())};
    } else if ([option isEqualToString:@"timelinePerformanceMode"]) {
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setTimelinePerformanceModeEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"timelinePerformanceMode": @(SpliceKit_isTimelinePerformanceModeEnabled()),
                 @"timelineInteractionSuspend": @(SpliceKit_isTimelineInteractionSuspendEnabled()),
                 @"timelinePlayheadOverlay": @(SpliceKit_isTimelinePlayheadOverlayEnabled()),
                 @"tlkOptimizedReload": @(SpliceKit_isTLKOptimizedReloadEnabled())};
    } else if ([option isEqualToString:@"timelineInteractionSuspend"]) {
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setTimelineInteractionSuspendEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"timelineInteractionSuspend": @(SpliceKit_isTimelineInteractionSuspendEnabled())};
    } else if ([option isEqualToString:@"timelinePlayheadOverlay"]) {
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setTimelinePlayheadOverlayEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"timelinePlayheadOverlay": @(SpliceKit_isTimelinePlayheadOverlayEnabled())};
    } else if ([option isEqualToString:@"tlkOptimizedReload"]) {
        if (!enabled) return @{@"error": @"'enabled' parameter required (true/false)"};
        SpliceKit_setTLKOptimizedReloadEnabled([enabled boolValue]);
        return @{@"status": @"ok",
                 @"tlkOptimizedReload": @(SpliceKit_isTLKOptimizedReloadEnabled())};
    }

    return @{@"error": [NSString stringWithFormat:@"Unknown option: %@", option]};
}

NSDictionary *SpliceKit_handleOptionsSet(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{ result = SpliceKit_setOption(params); });
    return result ?: @{@"error": @"Could not set option"};
}

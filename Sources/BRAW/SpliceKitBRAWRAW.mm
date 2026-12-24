//
//  SpliceKitBRAWRAW.mm
//  Enables the BRAW-specific inspector tile without the generic RAW processor
//  UI and keeps persisted clip adjustments in sync with the decoder cache.
//

#import "SpliceKitBRAWRAWInternal.h"

#ifdef __cplusplus
#define SPLICEKIT_BRAW_RAW_EXTERN_C extern "C"
#else
#define SPLICEKIT_BRAW_RAW_EXTERN_C extern
#endif

static NSString *const kSpliceKitBRAWRAWEnabledDefault = @"SpliceKitEnableBRAWRAWControls";

#pragma mark - Gate overrides (FFAsset / FFSourceVideoFig)
static IMP sSpliceKitBRAWRAWOriginalAssetSupportsToLogUI = NULL;
static IMP sSpliceKitBRAWRAWOriginalAssetSupportsToLog = NULL;
static IMP sSpliceKitBRAWRAWOriginalAssetSetRawProcessorSettings = NULL;
static IMP sSpliceKitBRAWRAWOriginalAssetGetRawProcessorSettings = NULL;
static IMP sSpliceKitBRAWRAWOriginalAssetNewProvider = NULL;
static IMP sSpliceKitBRAWRAWOriginalSourceSupportsAdjustments = NULL;
static IMP sSpliceKitBRAWRAWOriginalSourceSupportsToLog = NULL;
static IMP sSpliceKitBRAWRAWOriginalSourceSetRAWAdjustmentInfo = NULL;

static BOOL SpliceKitBRAWRAWAssetSupportsToLogUIOverride(id self, SEL _cmd) {
    if (SpliceKitBRAWRAWHasBRAWCodec(self)) return YES;
    if (sSpliceKitBRAWRAWOriginalAssetSupportsToLogUI) {
        return ((BOOL (*)(id, SEL))sSpliceKitBRAWRAWOriginalAssetSupportsToLogUI)(self, _cmd);
    }
    return NO;
}

static BOOL SpliceKitBRAWRAWAssetSupportsToLogOverride(id self, SEL _cmd) {
    if (SpliceKitBRAWRAWHasBRAWCodec(self)) return YES;
    if (sSpliceKitBRAWRAWOriginalAssetSupportsToLog) {
        return ((BOOL (*)(id, SEL))sSpliceKitBRAWRAWOriginalAssetSupportsToLog)(self, _cmd);
    }
    return NO;
}

static BOOL SpliceKitBRAWRAWSourceSupportsAdjustmentsOverride(id self, SEL _cmd) {
    if (SpliceKitBRAWRAWHasBRAWCodec(self)) return YES;
    if (sSpliceKitBRAWRAWOriginalSourceSupportsAdjustments) {
        return ((BOOL (*)(id, SEL))sSpliceKitBRAWRAWOriginalSourceSupportsAdjustments)(self, _cmd);
    }
    return NO;
}

static int SpliceKitBRAWRAWSourceSupportsToLogOverride(id self, SEL _cmd) {
    if (SpliceKitBRAWRAWHasBRAWCodec(self)) return 1;
    if (sSpliceKitBRAWRAWOriginalSourceSupportsToLog) {
        return ((int (*)(id, SEL))sSpliceKitBRAWRAWOriginalSourceSupportsToLog)(self, _cmd);
    }
    return 0;
}

#pragma mark - Settings mirror overrides
static void SpliceKitBRAWRAWAssetSetRawProcessorSettingsOverride(id self, SEL _cmd, id rawProcessorSettings) {
    if (sSpliceKitBRAWRAWOriginalAssetSetRawProcessorSettings) {
        ((void (*)(id, SEL, id))sSpliceKitBRAWRAWOriginalAssetSetRawProcessorSettings)(self, _cmd, rawProcessorSettings);
    }
    NSString *path = SpliceKitBRAWRAWNormalizedMediaPathFromObject(self);
    if (path.length == 0) return;

    SpliceKitBRAWAdjustmentInfo *info =
        [SpliceKitBRAWAdjustmentInfo infoFromRawProcessorSettings:rawProcessorSettings];
    NSDictionary *settings = info.settings;
    if (settings.count > 0) {
        SpliceKitBRAW_SetRAWSettingsForPath((__bridge CFStringRef)path,
                                            (__bridge CFDictionaryRef)settings);
    } else {
        SpliceKitBRAW_SetRAWSettingsForPath((__bridge CFStringRef)path, NULL);
    }
    SpliceKitBRAWRAWTrace([NSString stringWithFormat:@"asset rawProcessorSettings path=%@ keys=%@",
                           path, settings.allKeys ?: @[]]);
}

// Mirror FFAsset.rawProcessorSettings getter into our in-memory cache.
//
// The setter swizzle above only fires for live mutations from our HUD or
// FCPXML import — but NOT during library load, where FCP deserializes the
// dict directly into the ivar without going through the setter. Without a
// cache prime on load, the decoder reads an empty cache for the first decode
// (or every decode until the user touches a slider), which means persisted
// BRAW settings appear to "not apply" until adjusted.
//
// FCP calls -rawProcessorSettings frequently during render setup
// (FFAsset._copyVideoOverridesDict, _appendCacheIdentifierAdditions:, etc.),
// so hooking the getter gives us a guaranteed pull-time prime opportunity.
// We tag each asset with an associated-object "primed" sentinel so the hot
// path is just a pointer compare — no path resolution, no settings parsing.
static const void *kSpliceKitBRAWRAWPrimedKey = &kSpliceKitBRAWRAWPrimedKey;

static id SpliceKitBRAWRAWAssetGetRawProcessorSettingsOverride(id self, SEL _cmd) {
    id result = nil;
    if (sSpliceKitBRAWRAWOriginalAssetGetRawProcessorSettings) {
        result = ((id (*)(id, SEL))sSpliceKitBRAWRAWOriginalAssetGetRawProcessorSettings)(self, _cmd);
    }
    // Hot path: assets we've already primed return immediately.
    if (objc_getAssociatedObject(self, kSpliceKitBRAWRAWPrimedKey)) {
        return result;
    }
    if (![result isKindOfClass:[NSDictionary class]] || [(NSDictionary *)result count] == 0) {
        return result;
    }
    NSString *path = SpliceKitBRAWRAWNormalizedMediaPathFromObject(self);
    if (path.length == 0) return result;

    SpliceKitBRAWAdjustmentInfo *info =
        [SpliceKitBRAWAdjustmentInfo infoFromRawProcessorSettings:result];
    NSDictionary *settings = info.settings;
    if (settings.count > 0) {
        SpliceKitBRAW_SetRAWSettingsForPath((__bridge CFStringRef)path,
                                            (__bridge CFDictionaryRef)settings);
        SpliceKitBRAWRAWTrace([NSString stringWithFormat:
            @"primed cache from asset getter path=%@ keys=%@",
            path, settings.allKeys]);
    }
    // Mark primed even when settings is empty so we don't re-parse on every
    // get — the next mutation through setRawProcessorSettings: will refresh.
    objc_setAssociatedObject(self, kSpliceKitBRAWRAWPrimedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}

// Render-path cache prime — fires when FCP first asks the asset for its
// provider (which precedes any decode for the asset). The getter swizzle
// above only catches inspector / public callers; FCP's _newRAWSettingsSnapshot
// reads `self->_rawProcessorSettings` directly via the ivar, completely
// bypassing the getter — so persisted settings would never reach our cache
// until the user explicitly opened the inspector or moved a slider.
//
// By calling -rawProcessorSettings explicitly here (which goes through our
// getter swizzle), we ensure the cache is populated for any asset that's
// about to be rendered. Cheap on the hot path because the getter swizzle's
// fast-path is just an associated-object check.
static id SpliceKitBRAWRAWAssetNewProviderOverride(id self, SEL _cmd) {
    if ([self respondsToSelector:@selector(rawProcessorSettings)]) {
        (void)((id (*)(id, SEL))objc_msgSend)(self, @selector(rawProcessorSettings));
    }
    if (sSpliceKitBRAWRAWOriginalAssetNewProvider) {
        return ((id (*)(id, SEL))sSpliceKitBRAWRAWOriginalAssetNewProvider)(self, _cmd);
    }
    return nil;
}

static void SpliceKitBRAWRAWSourceSetRAWAdjustmentInfoOverride(id self, SEL _cmd, id rawAdjustmentInfo) {
    if (sSpliceKitBRAWRAWOriginalSourceSetRAWAdjustmentInfo) {
        ((void (*)(id, SEL, id))sSpliceKitBRAWRAWOriginalSourceSetRAWAdjustmentInfo)(self, _cmd, rawAdjustmentInfo);
    }
    NSString *path = SpliceKitBRAWRAWNormalizedMediaPathFromObject(self);
    if (path.length == 0) return;
    NSDictionary *settings = SpliceKitBRAWRAWSettingsDictFromRAWAdjustmentInfo(rawAdjustmentInfo);
    if (settings.count > 0) {
        SpliceKitBRAW_SetRAWSettingsForPath((__bridge CFStringRef)path,
                                            (__bridge CFDictionaryRef)settings);
        SpliceKitBRAWRAWTrace([NSString stringWithFormat:@"source rawAdjustmentInfo path=%@ keys=%@",
                               path, settings.allKeys ?: @[]]);
    }
}

#pragma mark - Hook installation
static BOOL SpliceKitBRAWRAWHookMethod(Class cls, SEL sel, IMP replacement, IMP *outOriginal, NSString *label) {
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) {
        SpliceKitBRAWRAWTrace([NSString stringWithFormat:@"%@ method not found", label]);
        return NO;
    }
    if (*outOriginal) {
        SpliceKitBRAWRAWTrace([NSString stringWithFormat:@"%@ already installed", label]);
        return YES;
    }
    *outOriginal = method_getImplementation(method);
    method_setImplementation(method, replacement);
    SpliceKitBRAWRAWTrace([NSString stringWithFormat:@"installed %@ swizzle", label]);
    return *outOriginal != NULL;
}

SPLICEKIT_BRAW_RAW_EXTERN_C BOOL SpliceKit_installBRAWRAWSettingsHooks(void) {
    if (!SpliceKit_isBRAWToolboxInstalled()) {
        SpliceKitBRAWRAWTrace(@"install skipped: Braw Toolbox not installed");
        return NO;
    }

    NSNumber *override = [[NSUserDefaults standardUserDefaults] objectForKey:kSpliceKitBRAWRAWEnabledDefault];
    BOOL enabled = override ? override.boolValue : YES;
    SpliceKitBRAWRAWTrace([NSString stringWithFormat:@"install enabled=%@",
                                                     enabled ? @"YES" : @"NO"]);
    if (!enabled) return NO;

    // Pre-register our runtime tile class as soon as FCP's Flexo is loaded.
    // Registration is idempotent; later calls from addTilesForItems: just
    // return the cached class.
    [SpliceKitBRAWInspectorTile registerTileClass];

    BOOL anyInstalled = NO;

    Class asset = objc_getClass("FFAsset");
    if (asset) {
        anyInstalled |= SpliceKitBRAWRAWHookMethod(asset,
            @selector(supportsRAWToLogConversionUI),
            (IMP)SpliceKitBRAWRAWAssetSupportsToLogUIOverride,
            &sSpliceKitBRAWRAWOriginalAssetSupportsToLogUI,
            @"FFAsset.supportsRAWToLogConversionUI");
        anyInstalled |= SpliceKitBRAWRAWHookMethod(asset,
            @selector(supportsRAWToLogConversion),
            (IMP)SpliceKitBRAWRAWAssetSupportsToLogOverride,
            &sSpliceKitBRAWRAWOriginalAssetSupportsToLog,
            @"FFAsset.supportsRAWToLogConversion");
        anyInstalled |= SpliceKitBRAWRAWHookMethod(asset,
            @selector(setRawProcessorSettings:),
            (IMP)SpliceKitBRAWRAWAssetSetRawProcessorSettingsOverride,
            &sSpliceKitBRAWRAWOriginalAssetSetRawProcessorSettings,
            @"FFAsset.setRawProcessorSettings:");
        anyInstalled |= SpliceKitBRAWRAWHookMethod(asset,
            @selector(rawProcessorSettings),
            (IMP)SpliceKitBRAWRAWAssetGetRawProcessorSettingsOverride,
            &sSpliceKitBRAWRAWOriginalAssetGetRawProcessorSettings,
            @"FFAsset.rawProcessorSettings");
        anyInstalled |= SpliceKitBRAWRAWHookMethod(asset,
            @selector(newProvider),
            (IMP)SpliceKitBRAWRAWAssetNewProviderOverride,
            &sSpliceKitBRAWRAWOriginalAssetNewProvider,
            @"FFAsset.newProvider");
    } else {
        SpliceKitBRAWRAWTrace(@"FFAsset class missing");
    }

    Class svf = objc_getClass("FFSourceVideoFig");
    if (svf) {
        anyInstalled |= SpliceKitBRAWRAWHookMethod(svf,
            @selector(supportsRAWAdjustments),
            (IMP)SpliceKitBRAWRAWSourceSupportsAdjustmentsOverride,
            &sSpliceKitBRAWRAWOriginalSourceSupportsAdjustments,
            @"FFSourceVideoFig.supportsRAWAdjustments");
        anyInstalled |= SpliceKitBRAWRAWHookMethod(svf,
            @selector(supportsRAWToLogConversion),
            (IMP)SpliceKitBRAWRAWSourceSupportsToLogOverride,
            &sSpliceKitBRAWRAWOriginalSourceSupportsToLog,
            @"FFSourceVideoFig.supportsRAWToLogConversion");
        anyInstalled |= SpliceKitBRAWRAWHookMethod(svf,
            @selector(setRAWAdjustmentInfo:),
            (IMP)SpliceKitBRAWRAWSourceSetRAWAdjustmentInfoOverride,
            &sSpliceKitBRAWRAWOriginalSourceSetRAWAdjustmentInfo,
            @"FFSourceVideoFig.setRAWAdjustmentInfo:");
    } else {
        SpliceKitBRAWRAWTrace(@"FFSourceVideoFig class missing");
    }

    SpliceKitBRAWRAWRegisterInspectorRPCs();
    return anyInstalled;
}

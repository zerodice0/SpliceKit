//
//  SpliceKitBRAWSettings.mm
//  Stores per-clip RAW settings and converts them to SDK processing attributes.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

static NSLock *SpliceKitBRAWRAWSettingsLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [[NSLock alloc] init];
    });
    return lock;
}

static NSMutableDictionary<NSString *, NSDictionary *> *SpliceKitBRAWRAWSettingsMap(void) {
    static NSMutableDictionary<NSString *, NSDictionary *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = [NSMutableDictionary dictionary];
    });
    return map;
}

SPLICEKIT_BRAW_EXTERN_C void SpliceKitBRAW_SetRAWSettingsForPath(CFStringRef pathRef, CFDictionaryRef settingsRef) {
    NSString *path = SpliceKitBRAWNormalizeProbePath((__bridge id)pathRef);
    if (!SpliceKitBRAWIsClipPath(path)) {
        return;
    }

    NSDictionary *settings = (__bridge NSDictionary *)settingsRef;
    NSDictionary *sanitized = [settings isKindOfClass:[NSDictionary class]] ? [settings copy] : nil;

    [SpliceKitBRAWRAWSettingsLock() lock];
    if (sanitized.count > 0) {
        SpliceKitBRAWRAWSettingsMap()[path] = sanitized;
    } else {
        [SpliceKitBRAWRAWSettingsMap() removeObjectForKey:path];
    }
    [SpliceKitBRAWRAWSettingsLock() unlock];

    SpliceKitBRAWTrace([NSString stringWithFormat:@"[raw-settings-cache] %@ %@",
                        sanitized.count > 0 ? @"store" : @"clear",
                        path]);

    // DELIBERATELY do NOT invalidate the cached host BRAW SDK clip entry on
    // settings changes. The decode path reads fresh settings per frame via
    // SpliceKitBRAW_CopyRAWSettingsForPath and applies them through
    // -[…ProcessingAttributes] passed to CreateJobDecodeAndProcessFrame. The
    // SDK clip handle's state doesn't depend on the settings, so tearing it
    // down forces an expensive reopen (file open + Metal pipeline rebuild)
    // for every slider tick. Was causing visibly slow updates and the
    // [host-decode] released/opened/invalidated log spam during HUD drags.
    //
    // (void)SpliceKitBRAWHostInvalidateEntry(path);  // intentionally disabled
}

SPLICEKIT_BRAW_EXTERN_C CFDictionaryRef SpliceKitBRAW_CopyRAWSettingsForPath(CFStringRef pathRef) {
    NSString *path = SpliceKitBRAWNormalizeProbePath((__bridge id)pathRef);
    if (!SpliceKitBRAWIsClipPath(path)) {
        return nullptr;
    }

    [SpliceKitBRAWRAWSettingsLock() lock];
    NSDictionary *settings = [SpliceKitBRAWRAWSettingsMap()[path] copy];
    [SpliceKitBRAWRAWSettingsLock() unlock];
    return settings ? (CFDictionaryRef)CFBridgingRetain(settings) : nullptr;
}

namespace {

static NSNumber *SpliceKitBRAWRAWNumberForKey(CFDictionaryRef settingsRef, NSString *key) {
    if (!settingsRef || key.length == 0) {
        return nil;
    }
    NSDictionary *settings = (__bridge NSDictionary *)settingsRef;
    id value = settings[key];
    if ([value isKindOfClass:[NSNumber class]]) {
        return value;
    }
    if ([value isKindOfClass:[NSString class]]) {
        NSString *string = [(NSString *)value stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (string.length == 0) {
            return nil;
        }
        return @([string doubleValue]);
    }
    return nil;
}

static BOOL SpliceKitBRAWSetVariantFromNumber(Variant *variant, NSNumber *number) {
    if (!variant || !number) {
        return NO;
    }

    switch (variant->vt) {
        case blackmagicRawVariantTypeU8:
        case blackmagicRawVariantTypeU16:
            variant->uiVal = (uint16_t)MAX(0, number.integerValue);
            return YES;
        case blackmagicRawVariantTypeS16:
            variant->iVal = (int16_t)number.integerValue;
            return YES;
        case blackmagicRawVariantTypeS32:
            variant->intVal = (int32_t)number.intValue;
            return YES;
        case blackmagicRawVariantTypeU32:
            variant->uintVal = (uint32_t)MAX(0, number.unsignedIntValue);
            return YES;
        case blackmagicRawVariantTypeFloat32:
            variant->fltVal = number.floatValue;
            return YES;
        case blackmagicRawVariantTypeFloat64:
            variant->dblVal = number.doubleValue;
            return YES;
        default:
            return NO;
    }
}

static void SpliceKitBRAWClampVariantToRange(Variant *value,
                                             const Variant *minValue,
                                             const Variant *maxValue)
{
    if (!value || !minValue || !maxValue || value->vt != minValue->vt || value->vt != maxValue->vt) {
        return;
    }

    switch (value->vt) {
        case blackmagicRawVariantTypeU16:
            value->uiVal = (uint16_t)MIN(MAX(value->uiVal, minValue->uiVal), maxValue->uiVal);
            break;
        case blackmagicRawVariantTypeS16:
            value->iVal = (int16_t)MIN(MAX(value->iVal, minValue->iVal), maxValue->iVal);
            break;
        case blackmagicRawVariantTypeS32:
            value->intVal = MIN(MAX(value->intVal, minValue->intVal), maxValue->intVal);
            break;
        case blackmagicRawVariantTypeU32:
            value->uintVal = MIN(MAX(value->uintVal, minValue->uintVal), maxValue->uintVal);
            break;
        case blackmagicRawVariantTypeFloat32:
            value->fltVal = MIN(MAX(value->fltVal, minValue->fltVal), maxValue->fltVal);
            break;
        case blackmagicRawVariantTypeFloat64:
            value->dblVal = MIN(MAX(value->dblVal, minValue->dblVal), maxValue->dblVal);
            break;
        default:
            break;
    }
}

static BOOL SpliceKitBRAWSetISOToNearestSupportedValue(IBlackmagicRawFrameProcessingAttributes *attributes,
                                                       Variant *value,
                                                       NSNumber *number)
{
    if (!attributes || !value || !number) {
        return NO;
    }

    uint32_t count = 0;
    bool readOnly = false;
    HRESULT listHR = attributes->GetISOList(nullptr, &count, &readOnly);
    if (listHR != S_OK || readOnly || count == 0) {
        return NO;
    }

    std::vector<uint32_t> isoList(count, 0);
    if (attributes->GetISOList(isoList.data(), &count, &readOnly) != S_OK || readOnly || count == 0) {
        return NO;
    }

    uint32_t requested = (uint32_t)MAX(0.0, number.doubleValue);
    uint32_t best = isoList[0];
    uint64_t bestDelta = (best > requested) ? (uint64_t)(best - requested) : (uint64_t)(requested - best);
    for (uint32_t candidate : isoList) {
        uint64_t delta = (candidate > requested) ? (uint64_t)(candidate - requested) : (uint64_t)(requested - candidate);
        if (delta < bestDelta) {
            best = candidate;
            bestDelta = delta;
        }
    }

    switch (value->vt) {
        case blackmagicRawVariantTypeU16:
            value->uiVal = (uint16_t)MIN(best, (uint32_t)UINT16_MAX);
            return YES;
        case blackmagicRawVariantTypeU32:
            value->uintVal = best;
            return YES;
        default:
            return NO;
    }
}

static BOOL SpliceKitBRAWApplyClipSetting(IBlackmagicRawClipProcessingAttributes *attributes,
                                          BlackmagicRawClipProcessingAttribute attribute,
                                          NSNumber *number,
                                          NSString *key,
                                          NSString *path)
{
    if (!attributes || !number) {
        return NO;
    }

    Variant current = {};
    if (VariantInit(&current) != S_OK) {
        return NO;
    }
    Variant minValue = {};
    Variant maxValue = {};
    VariantInit(&minValue);
    VariantInit(&maxValue);
    bool readOnly = false;

    BOOL applied = NO;
    HRESULT getHR = attributes->GetClipAttribute(attribute, &current);
    HRESULT setHR = E_FAIL;
    HRESULT rangeHR = attributes->GetClipAttributeRange(attribute, &minValue, &maxValue, &readOnly);
    if (getHR == S_OK &&
        !readOnly &&
        SpliceKitBRAWSetVariantFromNumber(&current, number)) {
        if (rangeHR == S_OK) {
            SpliceKitBRAWClampVariantToRange(&current, &minValue, &maxValue);
        }
        setHR = attributes->SetClipAttribute(attribute, &current);
    }
    if (getHR == S_OK && setHR == S_OK) {
        applied = YES;
    }
    VariantClear(&current);
    VariantClear(&minValue);
    VariantClear(&maxValue);

    if (applied) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[raw-settings-apply] clip %@ %@=%@",
                            path ?: @"<unknown>",
                            key,
                            number]);
    } else if (number) {
        SpliceKitBRAWTrace([NSString stringWithFormat:
                            @"[raw-settings-apply] clip-failed %@ %@=%@ getHR=%@ rangeHR=%@ readOnly=%d setHR=%@ variantType=%d",
                            path ?: @"<unknown>",
                            key,
                            number,
                            SpliceKitBRAWHRESULTString(getHR),
                            SpliceKitBRAWHRESULTString(rangeHR),
                            readOnly ? 1 : 0,
                            SpliceKitBRAWHRESULTString(setHR),
                            (int)current.vt]);
    }
    return applied;
}

static NSString *SpliceKitBRAWCopyClipStringAttribute(IBlackmagicRawClipProcessingAttributes *attributes,
                                                      BlackmagicRawClipProcessingAttribute attribute)
{
    if (!attributes) return nil;

    Variant value = {};
    if (VariantInit(&value) != S_OK) return nil;

    NSString *result = nil;
    if (attributes->GetClipAttribute(attribute, &value) == S_OK &&
        value.vt == blackmagicRawVariantTypeString &&
        value.bstrVal) {
        result = [(__bridge NSString *)value.bstrVal copy];
    }
    VariantClear(&value);
    return result;
}

static BOOL SpliceKitBRAWCopyClipUInt16Attribute(IBlackmagicRawClipProcessingAttributes *attributes,
                                                 BlackmagicRawClipProcessingAttribute attribute,
                                                 uint16_t *outValue)
{
    if (!attributes || !outValue) return NO;

    Variant value = {};
    if (VariantInit(&value) != S_OK) return NO;

    BOOL success = NO;
    if (attributes->GetClipAttribute(attribute, &value) == S_OK) {
        switch (value.vt) {
            case blackmagicRawVariantTypeU8:
            case blackmagicRawVariantTypeU16:
                *outValue = value.uiVal;
                success = YES;
                break;
            case blackmagicRawVariantTypeU32:
                *outValue = (uint16_t)MIN(value.uintVal, (uint32_t)UINT16_MAX);
                success = YES;
                break;
            default:
                break;
        }
    }

    VariantClear(&value);
    return success;
}

struct SpliceKitBRAWToneCurveDefaults {
    BOOL valid { NO };
    float contrast { 1.0f };
    float saturation { 1.0f };
    float midpoint { 0.0f };
    float highlights { 0.0f };
    float shadows { 0.0f };
    float blackLevel { 0.0f };
    float whiteLevel { 1.0f };
    uint16_t videoBlackLevel { 0 };
};

static BOOL SpliceKitBRAWSetClipStringAttribute(IBlackmagicRawClipProcessingAttributes *attributes,
                                                BlackmagicRawClipProcessingAttribute attribute,
                                                NSString *stringValue,
                                                NSString *key,
                                                NSString *path)
{
    if (!attributes || stringValue.length == 0) return NO;

    Variant value = {};
    if (VariantInit(&value) != S_OK) return NO;
    value.vt = blackmagicRawVariantTypeString;
    value.bstrVal = CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)stringValue);
    HRESULT hr = attributes->SetClipAttribute(attribute, &value);
    VariantClear(&value);

    if (hr == S_OK) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[raw-settings-apply] clip %@ %@=%@",
                            path ?: @"<unknown>",
                            key,
                            stringValue]);
        return YES;
    }

    SpliceKitBRAWTrace([NSString stringWithFormat:@"[raw-settings-apply] clip-failed %@ %@=%@ setHR=%@",
                        path ?: @"<unknown>",
                        key,
                        stringValue,
                        SpliceKitBRAWHRESULTString(hr)]);
    return NO;
}

static BOOL SpliceKitBRAWSetClipUInt16Attribute(IBlackmagicRawClipProcessingAttributes *attributes,
                                                BlackmagicRawClipProcessingAttribute attribute,
                                                uint16_t rawValue,
                                                NSString *key,
                                                NSString *path)
{
    if (!attributes) return NO;

    Variant value = {};
    Variant minimum = {};
    Variant maximum = {};
    if (VariantInit(&value) != S_OK || VariantInit(&minimum) != S_OK || VariantInit(&maximum) != S_OK) {
        VariantClear(&value);
        VariantClear(&minimum);
        VariantClear(&maximum);
        return NO;
    }

    bool readOnly = false;
    BOOL applied = NO;
    HRESULT getHR = attributes->GetClipAttribute(attribute, &value);
    HRESULT setHR = E_FAIL;
    HRESULT rangeHR = attributes->GetClipAttributeRange(attribute, &minimum, &maximum, &readOnly);
    if (getHR == S_OK && !readOnly) {
        switch (value.vt) {
            case blackmagicRawVariantTypeU8:
            case blackmagicRawVariantTypeU16:
                value.uiVal = rawValue;
                break;
            case blackmagicRawVariantTypeU32:
                value.uintVal = rawValue;
                break;
            default:
                goto cleanup;
        }
        if (rangeHR == S_OK) {
            SpliceKitBRAWClampVariantToRange(&value, &minimum, &maximum);
        }
        setHR = attributes->SetClipAttribute(attribute, &value);
        applied = (setHR == S_OK);
    }

cleanup:
    VariantClear(&value);
    VariantClear(&minimum);
    VariantClear(&maximum);

    if (applied) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[raw-settings-apply] clip %@ %@=%u",
                            path ?: @"<unknown>",
                            key ?: @"<unknown>",
                            (unsigned int)rawValue]);
    } else {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[raw-settings-apply] clip-failed %@ %@=%u getHR=%@ rangeHR=%@ readOnly=%d setHR=%@",
                            path ?: @"<unknown>",
                            key ?: @"<unknown>",
                            (unsigned int)rawValue,
                            SpliceKitBRAWHRESULTString(getHR),
                            SpliceKitBRAWHRESULTString(rangeHR),
                            readOnly ? 1 : 0,
                            SpliceKitBRAWHRESULTString(setHR)]);
    }
    return applied;
}

static BOOL SpliceKitBRAWToneCurveValueNeedsOverride(NSNumber *number, double neutralValue)
{
    if (!number) return NO;
    return fabs(number.doubleValue - neutralValue) > 0.001;
}

static SpliceKitBRAWToneCurveDefaults SpliceKitBRAWQueryToneCurveDefaults(IBlackmagicRaw *codec,
                                                                          IBlackmagicRawClip *clip,
                                                                          IBlackmagicRawClipProcessingAttributes *attributes,
                                                                          NSString *baseGamma,
                                                                          NSString *path)
{
    SpliceKitBRAWToneCurveDefaults defaults;
    if (!codec || !clip || !attributes || baseGamma.length == 0) {
        return defaults;
    }

    IBlackmagicRawToneCurve *toneCurve = nullptr;
    HRESULT interfaceHR = codec->QueryInterface(IID_IBlackmagicRawToneCurve, (LPVOID *)&toneCurve);
    if (interfaceHR != S_OK || !toneCurve) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[raw-settings-apply] clip %@ tonecurve-defaults toneCurveUnavailable hr=%@",
                            path ?: @"<unknown>",
                            SpliceKitBRAWHRESULTString(interfaceHR)]);
        return defaults;
    }

    uint16_t colorScienceGen = 0;
    SpliceKitBRAWCopyClipUInt16Attribute(attributes,
                                         blackmagicRawClipProcessingAttributeColorScienceGen,
                                         &colorScienceGen);

    CFStringRef cameraTypeRef = nullptr;
    NSString *cameraType = nil;
    if (clip->GetCameraType(&cameraTypeRef) == S_OK && cameraTypeRef) {
        cameraType = [(__bridge NSString *)cameraTypeRef copy];
        CFRelease(cameraTypeRef);
    }

    HRESULT toneHR = toneCurve->GetToneCurve((__bridge CFStringRef)(cameraType ?: @""),
                                             (__bridge CFStringRef)baseGamma,
                                             colorScienceGen,
                                             &defaults.contrast,
                                             &defaults.saturation,
                                             &defaults.midpoint,
                                             &defaults.highlights,
                                             &defaults.shadows,
                                             &defaults.blackLevel,
                                             &defaults.whiteLevel,
                                             &defaults.videoBlackLevel);
    toneCurve->Release();

    if (toneHR == S_OK) {
        defaults.valid = YES;
        SpliceKitBRAWTrace([NSString stringWithFormat:
                            @"[raw-settings-apply] clip %@ tonecurve-defaults camera=%@ gamma=%@ gen=%u contrast=%g saturation=%g midpoint=%g highlights=%g shadows=%g black=%g white=%g videoBlack=%u",
                            path ?: @"<unknown>",
                            cameraType ?: @"<nil>",
                            baseGamma,
                            (unsigned int)colorScienceGen,
                            defaults.contrast,
                            defaults.saturation,
                            defaults.midpoint,
                            defaults.highlights,
                            defaults.shadows,
                            defaults.blackLevel,
                            defaults.whiteLevel,
                            (unsigned int)defaults.videoBlackLevel]);
    } else {
        SpliceKitBRAWTrace([NSString stringWithFormat:
                            @"[raw-settings-apply] clip %@ tonecurve-defaults failed camera=%@ gamma=%@ gen=%u hr=%@",
                            path ?: @"<unknown>",
                            cameraType ?: @"<nil>",
                            baseGamma,
                            (unsigned int)colorScienceGen,
                            SpliceKitBRAWHRESULTString(toneHR)]);
    }

    return defaults;
}

static void SpliceKitBRAWEnsureToneCurveModeIfNeeded(IBlackmagicRaw *codec,
                                                     IBlackmagicRawClip *clip,
                                                     IBlackmagicRawClipProcessingAttributes *attributes,
                                                     NSNumber *saturation,
                                                     NSNumber *contrast,
                                                     NSNumber *highlights,
                                                     NSNumber *shadows,
                                                     NSString *path)
{
    if (!attributes) return;

    BOOL wantsToneCurveOverride =
        SpliceKitBRAWToneCurveValueNeedsOverride(saturation, 1.0) ||
        SpliceKitBRAWToneCurveValueNeedsOverride(contrast, 1.0) ||
        SpliceKitBRAWToneCurveValueNeedsOverride(highlights, 0.0) ||
        SpliceKitBRAWToneCurveValueNeedsOverride(shadows, 0.0);
    if (!wantsToneCurveOverride) return;

    NSString *gamma = SpliceKitBRAWCopyClipStringAttribute(attributes, blackmagicRawClipProcessingAttributeGamma);
    NSString *gamut = SpliceKitBRAWCopyClipStringAttribute(attributes, blackmagicRawClipProcessingAttributeGamut);
    SpliceKitBRAWTrace([NSString stringWithFormat:@"[raw-settings-apply] clip %@ tonecurve-mode current gamma=%@ gamut=%@",
                        path ?: @"<unknown>",
                        gamma ?: @"<nil>",
                        gamut ?: @"<nil>"]);

    NSSet<NSString *> *supportedGammaNames = [NSSet setWithArray:@[
        @"Blackmagic Design Film",
        @"Blackmagic Design Extended Video",
        @"Blackmagic Design Custom",
    ]];
    BOOL gammaSupported = gamma.length > 0 && [supportedGammaNames containsObject:gamma];
    BOOL gamutSupported = [gamut isEqualToString:@"Blackmagic Design"];
    NSString *baseGamma = gammaSupported ? gamma : @"Blackmagic Design Film";

    if (!gamutSupported) {
        SpliceKitBRAWSetClipStringAttribute(attributes,
                                            blackmagicRawClipProcessingAttributeGamut,
                                            @"Blackmagic Design",
                                            @"gamut",
                                            path);
    }

    SpliceKitBRAWToneCurveDefaults defaults =
        SpliceKitBRAWQueryToneCurveDefaults(codec, clip, attributes, baseGamma, path);

    if (![gamma isEqualToString:@"Blackmagic Design Custom"]) {
        SpliceKitBRAWSetClipStringAttribute(attributes,
                                            blackmagicRawClipProcessingAttributeGamma,
                                            @"Blackmagic Design Custom",
                                            @"gamma",
                                            path);
    }

    if (defaults.valid) {
        SpliceKitBRAWApplyClipSetting(attributes,
                                      blackmagicRawClipProcessingAttributeToneCurveContrast,
                                      @(defaults.contrast),
                                      @"toneCurveDefaultContrast",
                                      path);
        SpliceKitBRAWApplyClipSetting(attributes,
                                      blackmagicRawClipProcessingAttributeToneCurveSaturation,
                                      @(defaults.saturation),
                                      @"toneCurveDefaultSaturation",
                                      path);
        SpliceKitBRAWApplyClipSetting(attributes,
                                      blackmagicRawClipProcessingAttributeToneCurveMidpoint,
                                      @(defaults.midpoint),
                                      @"toneCurveDefaultMidpoint",
                                      path);
        SpliceKitBRAWApplyClipSetting(attributes,
                                      blackmagicRawClipProcessingAttributeToneCurveHighlights,
                                      @(defaults.highlights),
                                      @"toneCurveDefaultHighlights",
                                      path);
        SpliceKitBRAWApplyClipSetting(attributes,
                                      blackmagicRawClipProcessingAttributeToneCurveShadows,
                                      @(defaults.shadows),
                                      @"toneCurveDefaultShadows",
                                      path);
        SpliceKitBRAWApplyClipSetting(attributes,
                                      blackmagicRawClipProcessingAttributeToneCurveBlackLevel,
                                      @(defaults.blackLevel),
                                      @"toneCurveDefaultBlackLevel",
                                      path);
        SpliceKitBRAWApplyClipSetting(attributes,
                                      blackmagicRawClipProcessingAttributeToneCurveWhiteLevel,
                                      @(defaults.whiteLevel),
                                      @"toneCurveDefaultWhiteLevel",
                                      path);
        SpliceKitBRAWSetClipUInt16Attribute(attributes,
                                            blackmagicRawClipProcessingAttributeToneCurveVideoBlackLevel,
                                            defaults.videoBlackLevel,
                                            @"toneCurveDefaultVideoBlackLevel",
                                            path);
    }
}

} // namespace

IBlackmagicRawClipProcessingAttributes *SpliceKitBRAWCreateClipProcessingOverride(IBlackmagicRaw *codec,
                                                                                          IBlackmagicRawClip *clip,
                                                                                          CFDictionaryRef settingsRef,
                                                                                          NSString *path)
{
    if (!clip || !settingsRef) {
        return nullptr;
    }

    NSNumber *saturation        = SpliceKitBRAWRAWNumberForKey(settingsRef, @"saturation");
    NSNumber *contrast          = SpliceKitBRAWRAWNumberForKey(settingsRef, @"contrast");
    NSNumber *highlights        = SpliceKitBRAWRAWNumberForKey(settingsRef, @"highlights");
    NSNumber *shadows           = SpliceKitBRAWRAWNumberForKey(settingsRef, @"shadows");
    NSNumber *midpoint          = SpliceKitBRAWRAWNumberForKey(settingsRef, @"midpoint");
    NSNumber *blackLevel        = SpliceKitBRAWRAWNumberForKey(settingsRef, @"blackLevel");
    NSNumber *whiteLevel        = SpliceKitBRAWRAWNumberForKey(settingsRef, @"whiteLevel");
    NSNumber *videoBlackLevel   = SpliceKitBRAWRAWNumberForKey(settingsRef, @"videoBlackLevel");
    NSNumber *highlightRecovery = SpliceKitBRAWRAWNumberForKey(settingsRef, @"highlightRecovery");
    NSNumber *gamutCompression  = SpliceKitBRAWRAWNumberForKey(settingsRef, @"gamutCompression");
    NSNumber *colorScienceGen   = SpliceKitBRAWRAWNumberForKey(settingsRef, @"colorScienceGen");
    NSNumber *analogGainClip    = SpliceKitBRAWRAWNumberForKey(settingsRef, @"analogGainClip");

    NSString *gammaString = nil;
    NSString *gamutString = nil;
    NSString *post3DLUTMode = nil;
    {
        NSDictionary *dict = (__bridge NSDictionary *)settingsRef;
        id g = dict[@"gamma"];
        if ([g isKindOfClass:[NSString class]]) gammaString = (NSString *)g;
        id u = dict[@"gamut"];
        if ([u isKindOfClass:[NSString class]]) gamutString = (NSString *)u;
        id l = dict[@"post3DLUTMode"];
        if ([l isKindOfClass:[NSString class]]) post3DLUTMode = (NSString *)l;
    }

    BOOL hasNumeric =
        saturation || contrast || highlights || shadows ||
        midpoint || blackLevel || whiteLevel || videoBlackLevel ||
        highlightRecovery || gamutCompression || colorScienceGen ||
        analogGainClip;
    BOOL hasString = (gammaString.length > 0) || (gamutString.length > 0) || (post3DLUTMode.length > 0);
    if (!hasNumeric && !hasString) {
        return nullptr;
    }

    IBlackmagicRawClipProcessingAttributes *attributes = nullptr;
    if (clip->CloneClipProcessingAttributes(&attributes) != S_OK || !attributes) {
        return nullptr;
    }

    // String attributes go FIRST. Some tone-curve fields are gated by Gamma
    // mode being "Custom"; setting Gamma early lets the subsequent SetClipAttribute
    // calls land cleanly.
    BOOL touched = NO;
    if (gammaString.length > 0) {
        touched |= SpliceKitBRAWSetClipStringAttribute(attributes,
                                                       blackmagicRawClipProcessingAttributeGamma,
                                                       gammaString, @"gamma", path);
    }
    if (gamutString.length > 0) {
        touched |= SpliceKitBRAWSetClipStringAttribute(attributes,
                                                       blackmagicRawClipProcessingAttributeGamut,
                                                       gamutString, @"gamut", path);
    }
    if (post3DLUTMode.length > 0) {
        touched |= SpliceKitBRAWSetClipStringAttribute(attributes,
                                                       blackmagicRawClipProcessingAttributePost3DLUTMode,
                                                       post3DLUTMode, @"post3DLUTMode", path);
    }

    // Tone-curve overrides need Gamma=Custom; ensure that's set if any
    // tone-curve numeric attribute changed and the user didn't explicitly pick
    // a different gamma. The helper handles "Blackmagic Design Custom"
    // switching idempotently.
    SpliceKitBRAWEnsureToneCurveModeIfNeeded(codec, clip, attributes,
                                             saturation, contrast, highlights, shadows, path);

    // Tone-curve floats.
    touched |= SpliceKitBRAWApplyClipSetting(attributes,
                                             blackmagicRawClipProcessingAttributeToneCurveSaturation,
                                             saturation, @"saturation", path);
    touched |= SpliceKitBRAWApplyClipSetting(attributes,
                                             blackmagicRawClipProcessingAttributeToneCurveContrast,
                                             contrast, @"contrast", path);
    touched |= SpliceKitBRAWApplyClipSetting(attributes,
                                             blackmagicRawClipProcessingAttributeToneCurveHighlights,
                                             highlights, @"highlights", path);
    touched |= SpliceKitBRAWApplyClipSetting(attributes,
                                             blackmagicRawClipProcessingAttributeToneCurveShadows,
                                             shadows, @"shadows", path);
    touched |= SpliceKitBRAWApplyClipSetting(attributes,
                                             blackmagicRawClipProcessingAttributeToneCurveMidpoint,
                                             midpoint, @"midpoint", path);
    touched |= SpliceKitBRAWApplyClipSetting(attributes,
                                             blackmagicRawClipProcessingAttributeToneCurveBlackLevel,
                                             blackLevel, @"blackLevel", path);
    touched |= SpliceKitBRAWApplyClipSetting(attributes,
                                             blackmagicRawClipProcessingAttributeToneCurveWhiteLevel,
                                             whiteLevel, @"whiteLevel", path);
    touched |= SpliceKitBRAWApplyClipSetting(attributes,
                                             blackmagicRawClipProcessingAttributeAnalogGain,
                                             analogGainClip, @"analogGainClip", path);

    // u16 attributes — apply via the same helper; the variant clamping handles
    // the type coercion. ApplyClipSetting accepts any NSNumber and matches
    // the Variant type the SDK reports for that attribute.
    touched |= SpliceKitBRAWApplyClipSetting(attributes,
                                             blackmagicRawClipProcessingAttributeToneCurveVideoBlackLevel,
                                             videoBlackLevel, @"videoBlackLevel", path);
    touched |= SpliceKitBRAWApplyClipSetting(attributes,
                                             blackmagicRawClipProcessingAttributeHighlightRecovery,
                                             highlightRecovery, @"highlightRecovery", path);
    touched |= SpliceKitBRAWApplyClipSetting(attributes,
                                             blackmagicRawClipProcessingAttributeGamutCompressionEnable,
                                             gamutCompression, @"gamutCompression", path);
    touched |= SpliceKitBRAWApplyClipSetting(attributes,
                                             blackmagicRawClipProcessingAttributeColorScienceGen,
                                             colorScienceGen, @"colorScienceGen", path);

    if (!touched) {
        attributes->Release();
        return nullptr;
    }
    return attributes;
}

namespace {

static BOOL SpliceKitBRAWApplyFrameSetting(IBlackmagicRawFrameProcessingAttributes *attributes,
                                           BlackmagicRawFrameProcessingAttribute attribute,
                                           NSNumber *number,
                                           NSString *key,
                                           NSString *path)
{
    if (!attributes || !number) {
        return NO;
    }

    Variant current = {};
    if (VariantInit(&current) != S_OK) {
        return NO;
    }
    Variant minValue = {};
    Variant maxValue = {};
    VariantInit(&minValue);
    VariantInit(&maxValue);
    bool readOnly = false;

    BOOL applied = NO;
    HRESULT getHR = attributes->GetFrameAttribute(attribute, &current);
    HRESULT setHR = E_FAIL;
    HRESULT rangeHR = attributes->GetFrameAttributeRange(attribute, &minValue, &maxValue, &readOnly);
    if (getHR == S_OK &&
        !readOnly &&
        (attribute == blackmagicRawFrameProcessingAttributeISO
            ? SpliceKitBRAWSetISOToNearestSupportedValue(attributes, &current, number)
            : SpliceKitBRAWSetVariantFromNumber(&current, number))) {
        if (attribute != blackmagicRawFrameProcessingAttributeISO && rangeHR == S_OK) {
            SpliceKitBRAWClampVariantToRange(&current, &minValue, &maxValue);
        }
        setHR = attributes->SetFrameAttribute(attribute, &current);
    }
    if (getHR == S_OK && setHR == S_OK) {
        applied = YES;
    }
    VariantClear(&current);
    VariantClear(&minValue);
    VariantClear(&maxValue);

    if (applied) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[raw-settings-apply] frame %@ %@=%@",
                            path ?: @"<unknown>",
                            key,
                            number]);
    } else if (number) {
        SpliceKitBRAWTrace([NSString stringWithFormat:
                            @"[raw-settings-apply] frame-failed %@ %@=%@ getHR=%@ rangeHR=%@ readOnly=%d setHR=%@ variantType=%d",
                            path ?: @"<unknown>",
                            key,
                            number,
                            SpliceKitBRAWHRESULTString(getHR),
                            SpliceKitBRAWHRESULTString(rangeHR),
                            readOnly ? 1 : 0,
                            SpliceKitBRAWHRESULTString(setHR),
                            (int)current.vt]);
    }
    return applied;
}

} // namespace

IBlackmagicRawFrameProcessingAttributes *SpliceKitBRAWCreateFrameProcessingOverride(IBlackmagicRawFrame *frame,
                                                                                            CFDictionaryRef settingsRef,
                                                                                            NSString *path)
{
    if (!frame || !settingsRef) {
        return nullptr;
    }

    NSNumber *iso        = SpliceKitBRAWRAWNumberForKey(settingsRef, @"iso");
    NSNumber *kelvin     = SpliceKitBRAWRAWNumberForKey(settingsRef, @"kelvin");
    NSNumber *tint       = SpliceKitBRAWRAWNumberForKey(settingsRef, @"tint");
    NSNumber *exposure   = SpliceKitBRAWRAWNumberForKey(settingsRef, @"exposure");
    NSNumber *analogGain = SpliceKitBRAWRAWNumberForKey(settingsRef, @"analogGain");
    if (!iso && !kelvin && !tint && !exposure && !analogGain) {
        return nullptr;
    }

    IBlackmagicRawFrameProcessingAttributes *attributes = nullptr;
    if (frame->CloneFrameProcessingAttributes(&attributes) != S_OK || !attributes) {
        return nullptr;
    }

    BOOL touched = NO;
    touched |= SpliceKitBRAWApplyFrameSetting(attributes,
                                              blackmagicRawFrameProcessingAttributeISO,
                                              iso, @"iso", path);
    touched |= SpliceKitBRAWApplyFrameSetting(attributes,
                                              blackmagicRawFrameProcessingAttributeWhiteBalanceKelvin,
                                              kelvin, @"kelvin", path);
    touched |= SpliceKitBRAWApplyFrameSetting(attributes,
                                              blackmagicRawFrameProcessingAttributeWhiteBalanceTint,
                                              tint, @"tint", path);
    touched |= SpliceKitBRAWApplyFrameSetting(attributes,
                                              blackmagicRawFrameProcessingAttributeExposure,
                                              exposure, @"exposure", path);
    touched |= SpliceKitBRAWApplyFrameSetting(attributes,
                                              blackmagicRawFrameProcessingAttributeAnalogGain,
                                              analogGain, @"analogGain", path);
    if (!touched) {
        attributes->Release();
        return nullptr;
    }
    return attributes;
}

#endif

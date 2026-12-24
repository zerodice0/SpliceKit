//
//  SpliceKitBRAWSettingsToneCurve.mm
//  Selects clip tone curve modes and restores the corresponding SDK defaults.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

namespace {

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

} // namespace

void SpliceKitBRAWEnsureToneCurveModeIfNeeded(IBlackmagicRaw *codec,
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

#endif

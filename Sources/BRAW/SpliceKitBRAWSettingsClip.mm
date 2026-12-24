//
//  SpliceKitBRAWSettingsClip.mm
//  Applies clip-wide RAW processing overrides.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

BOOL SpliceKitBRAWApplyClipSetting(IBlackmagicRawClipProcessingAttributes *attributes,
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

BOOL SpliceKitBRAWSetClipStringAttribute(IBlackmagicRawClipProcessingAttributes *attributes,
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

#endif

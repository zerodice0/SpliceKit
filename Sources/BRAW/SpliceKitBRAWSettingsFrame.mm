//
//  SpliceKitBRAWSettingsFrame.mm
//  Applies per-frame RAW processing overrides, including supported ISO values.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

namespace {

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

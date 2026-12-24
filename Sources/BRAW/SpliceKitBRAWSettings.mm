//
//  SpliceKitBRAWSettings.mm
//  Stores per-clip RAW settings and converts numeric settings to SDK values.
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

NSNumber *SpliceKitBRAWRAWNumberForKey(CFDictionaryRef settingsRef, NSString *key) {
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

BOOL SpliceKitBRAWSetVariantFromNumber(Variant *variant, NSNumber *number) {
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

void SpliceKitBRAWClampVariantToRange(Variant *value,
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

#endif

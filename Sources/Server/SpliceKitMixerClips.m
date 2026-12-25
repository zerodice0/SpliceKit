//
//  SpliceKitMixerClips.m
//  Finds audio clips, roles, and effect stacks in the timeline.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Mixer Handlers

// Helper: get effectStack from a clip, handling compound clips
id SpliceKit_getClipEffectStack(id clip) {
    if (!clip) return nil;

    // Role-bearing collections have their own audio effect stack. Prefer that over
    // the first contained media component so connected stems keep separate gain.
    if ([clip isKindOfClass:objc_getClass("FFAnchoredCollection")]) {
        @try {
            SEL audioEffectsSel = NSSelectorFromString(@"audioEffects");
            if ([clip respondsToSelector:audioEffectsSel]) {
                id audioES = ((id (*)(id, SEL))objc_msgSend)(clip, audioEffectsSel);
                if (audioES) return audioES;
            }

            id items = [clip valueForKey:@"containedItems"];
            if ([items isKindOfClass:[NSArray class]] && [(NSArray *)items count] > 0) {
                id firstItem = [(NSArray *)items firstObject];
                if ([firstItem respondsToSelector:@selector(effectStack)]) {
                    id es = ((id (*)(id, SEL))objc_msgSend)(firstItem, @selector(effectStack));
                    if (es) return es;
                }
            }
        } @catch (NSException *e) {}
    }

    // Direct effectStack access
    if ([clip respondsToSelector:@selector(effectStack)]) {
        return ((id (*)(id, SEL))objc_msgSend)(clip, @selector(effectStack));
    }
    return nil;
}

// Resolve a role name through the active libraries before trying the clip's fallback.
NSString *SpliceKit_readClipRole(id clip, NSMutableDictionary<NSString *, id> *roleNamesByUID) {
    if (!clip) return nil;

    @try {
        SEL ariSel = NSSelectorFromString(@"audioRoleIdentifier");
        if (![clip respondsToSelector:ariSel]) return nil;

        id roleUID = ((id (*)(id, SEL))objc_msgSend)(clip, ariSel);
        if (!roleUID || ![roleUID isKindOfClass:[NSString class]]) return nil;

        id cached = roleNamesByUID[roleUID];
        if (!cached) {
            NSArray *libs = SpliceKit_activeLibraries();
            if (libs.count == 0) return nil;

            SEL findSel = NSSelectorFromString(@"findRoleWithUID:");
            for (id library in libs) {
                if (![library respondsToSelector:findSel]) continue;

                id role = ((id (*)(id, SEL, id))objc_msgSend)(library, findSel, roleUID);
                if (![role respondsToSelector:@selector(displayName)]) continue;

                id name = ((id (*)(id, SEL))objc_msgSend)(role, @selector(displayName));
                if ([name isKindOfClass:[NSString class]] && [(NSString *)name length] > 0) {
                    roleNamesByUID[roleUID] = name;
                    return name;
                }
            }
            roleNamesByUID[roleUID] = [NSNull null];
        } else if (cached != [NSNull null]) {
            return cached;
        }
    } @catch (NSException *e) {}

    // The built-in guess depends on the clip, not the unresolved UID.
    @try {
        SEL guessSel = NSSelectorFromString(@"guessAudioBuiltInMainRoleUID");
        if ([clip respondsToSelector:guessSel]) {
            id uid = ((id (*)(id, SEL))objc_msgSend)(clip, guessSel);
            if ([uid isKindOfClass:[NSString class]]) {
                if ([uid isEqualToString:@"AzxbPvadwQbKPP4kwdFxLVg"]) return @"Dialogue";
                if ([uid isEqualToString:@"A4bkI8U6kRJmBTQDqKJcJrg"]) return @"Music";
                if ([uid isEqualToString:@"ASw2gOhIuSd2wQ8jgLyN3Ew"]) return @"Effects";
            }
        }
    } @catch (NSException *e) {}

    return nil;
}

NSString *SpliceKit_rawClipRoleUID(id clip) {
    if (!clip) return nil;
    @try {
        SEL ariSel = NSSelectorFromString(@"audioRoleIdentifier");
        if ([clip respondsToSelector:ariSel]) {
            id roleUID = ((id (*)(id, SEL))objc_msgSend)(clip, ariSel);
            if ([roleUID isKindOfClass:[NSString class]] && [roleUID length] > 0) {
                return roleUID;
            }
        }

        SEL guessSel = NSSelectorFromString(@"guessAudioBuiltInMainRoleUID");
        if ([clip respondsToSelector:guessSel]) {
            id roleUID = ((id (*)(id, SEL))objc_msgSend)(clip, guessSel);
            if ([roleUID isKindOfClass:[NSString class]] && [roleUID length] > 0) {
                return roleUID;
            }
        }
    } @catch (NSException *e) {}
    return nil;
}

// Helper: read the FCP role color for a clip as RGB hex string (e.g. "#3A7D44")
static NSString *SpliceKit_readClipRoleColor(id clip) {
    if (!clip) return nil;
    @try {
        Class colorForRole = objc_getClass("FFColorForRole");
        if (!colorForRole) return nil;
        SEL csSel = NSSelectorFromString(@"colorSchemeForRolesOfObject:");
        if (![colorForRole respondsToSelector:csSel]) return nil;

        id scheme = ((id (*)(Class, SEL, id))objc_msgSend)(colorForRole, csSel, clip);
        if (!scheme) return nil;

        // Use itemForegroundColor for bright text, fall back to baseColor
        SEL fgSel = NSSelectorFromString(@"itemForegroundColor");
        SEL baseSel = NSSelectorFromString(@"baseColor");
        NSColor *color = nil;
        if ([scheme respondsToSelector:fgSel])
            color = ((id (*)(id, SEL))objc_msgSend)(scheme, fgSel);
        if (!color && [scheme respondsToSelector:baseSel])
            color = ((id (*)(id, SEL))objc_msgSend)(scheme, baseSel);
        if (!color) return nil;

        // Convert to sRGB and extract components
        NSColor *rgb = [color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        if (!rgb) return nil;
        CGFloat r, g, b, a;
        [rgb getRed:&r green:&g blue:&b alpha:&a];
        return [NSString stringWithFormat:@"#%02X%02X%02X",
            (int)(r * 255), (int)(g * 255), (int)(b * 255)];
    } @catch (NSException *e) {}
    return nil;
}

NSArray *SpliceKit_mixerArrayFromContainer(id value) {
    if (!value) return nil;
    if ([value isKindOfClass:[NSArray class]]) return value;
    if ([value isKindOfClass:[NSSet class]]) return [(NSSet *)value allObjects];
    SEL allObjectsSel = NSSelectorFromString(@"allObjects");
    if ([value respondsToSelector:allObjectsSel]) {
        @try {
            id arr = ((id (*)(id, SEL))objc_msgSend)(value, allObjectsSel);
            if ([arr isKindOfClass:[NSArray class]]) return arr;
        } @catch (NSException *e) {}
    }
    return nil;
}

BOOL SpliceKit_mixerIsCollectionLike(id item) {
    if (!item) return NO;
    NSString *cls = NSStringFromClass([item class]) ?: @"";
    return [cls containsString:@"Collection"] ||
           [cls containsString:@"Storyline"] ||
           [cls containsString:@"Sequence"] ||
           [cls containsString:@"Container"];
}

BOOL SpliceKit_mixerIsSkippableItem(id item) {
    NSString *cls = NSStringFromClass([item class]) ?: @"";
    return [cls containsString:@"Gap"] || [cls containsString:@"Transition"];
}

static BOOL SpliceKit_mixerHasExplicitAudioRole(id item) {
    NSString *roleUID = SpliceKit_rawClipRoleUID(item);
    return roleUID.length > 0;
}

static BOOL SpliceKit_mixerHasAudio(id item) {
    if (!item) return NO;
    @try {
        SEL hasAudioSel = NSSelectorFromString(@"hasAudio");
        if ([item respondsToSelector:hasAudioSel]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(item, hasAudioSel);
        }
    } @catch (NSException *e) {}
    return NO;
}

static BOOL SpliceKit_mixerIsAudioCarrier(id item) {
    if (!item || SpliceKit_mixerIsSkippableItem(item)) return NO;

    NSString *cls = NSStringFromClass([item class]) ?: @"";
    if (SpliceKit_mixerIsCollectionLike(item)) {
        return NO;
    }

    SEL aeSel = NSSelectorFromString(@"audioEffectsForIdentifier:");
    SEL ariSel = NSSelectorFromString(@"audioRoleIdentifier");
    SEL volSel = NSSelectorFromString(@"audioLevelChannel");
    return [item respondsToSelector:aeSel] ||
           [item respondsToSelector:ariSel] ||
           [item respondsToSelector:volSel] ||
           [cls containsString:@"MediaComponent"];
}

static BOOL SpliceKit_mixerTryReadEffectiveRange(id primaryObj, SEL erSel, id item,
                                                 double *outStartSec, double *outEndSec) {
    if (!primaryObj || !item || !erSel || !outStartSec || !outEndSec) return NO;
    @try {
        SpliceKit_CMTimeRange range = ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(
            primaryObj, erSel, item);
        if (range.start.timescale <= 0 || range.duration.timescale <= 0) return NO;
        double startSec = (double)range.start.value / range.start.timescale;
        double durSec = (double)range.duration.value / range.duration.timescale;
        if (!isfinite(startSec) || !isfinite(durSec) || durSec <= 0.0) return NO;
        *outStartSec = startSec;
        *outEndSec = startSec + durSec;
        return YES;
    } @catch (NSException *e) {}
    return NO;
}

void SpliceKit_mixerCollectClipEntries(id item,
                                              id primaryObj,
                                              SEL erSel,
                                              BOOL canGetRange,
                                              NSInteger inheritedLane,
                                              double inheritedStartSec,
                                              double inheritedEndSec,
                                              NSMutableArray *out,
                                              NSMutableSet<NSString *> *visited,
                                              NSMutableDictionary<NSString *, id> *roleNamesByUID) {
    if (!item || !out || !visited) return;

    NSString *visitKey = SpliceKit_handlePointerKey(item);
    if (visitKey.length == 0 || [visited containsObject:visitKey]) return;
    [visited addObject:visitKey];

    if (SpliceKit_mixerIsSkippableItem(item)) return;

    NSInteger lane = inheritedLane;
    @try {
        SEL laneSel = NSSelectorFromString(@"anchoredLane");
        if ([item respondsToSelector:laneSel]) {
            lane = (NSInteger)((long long (*)(id, SEL))objc_msgSend)(item, laneSel);
        }
    } @catch (NSException *e) {}

    double startSec = inheritedStartSec;
    double endSec = inheritedEndSec;
    if (canGetRange) {
        double rangeStart = 0.0;
        double rangeEnd = 0.0;
        if (SpliceKit_mixerTryReadEffectiveRange(primaryObj, erSel, item, &rangeStart, &rangeEnd)) {
            startSec = rangeStart;
            endSec = rangeEnd;
        }
    }

    SEL containedSel = NSSelectorFromString(@"containedItems");
    NSArray *contained = [item respondsToSelector:containedSel]
        ? SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(item, containedSel))
        : nil;

    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    NSArray *anchored = [item respondsToSelector:anchoredSel]
        ? SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(item, anchoredSel))
        : nil;

    BOOL collectionRoleCarrier = SpliceKit_mixerIsCollectionLike(item) &&
                                 SpliceKit_mixerHasExplicitAudioRole(item) &&
                                 SpliceKit_mixerHasAudio(item);
    if ((collectionRoleCarrier || SpliceKit_mixerIsAudioCarrier(item)) &&
        endSec > startSec + 0.0001) {
        NSString *role = SpliceKit_readClipRole(item, roleNamesByUID) ?: @"Dialogue";
        NSString *roleUID = SpliceKit_rawClipRoleUID(item) ?: @"";
        NSString *roleColor = SpliceKit_readClipRoleColor(item) ?: @"";
        [out addObject:@{
            @"item": item,
            @"role": role,
            @"roleUID": roleUID,
            @"roleColor": roleColor,
            @"start": @(startSec),
            @"end": @(endSec),
            @"lane": @(lane),
        }];
    }

    if (!collectionRoleCarrier) {
        for (id child in contained) {
            SpliceKit_mixerCollectClipEntries(child, primaryObj, erSel, canGetRange,
                                              lane, startSec, endSec, out, visited, roleNamesByUID);
        }
    }
    for (id child in anchored) {
        SpliceKit_mixerCollectClipEntries(child, primaryObj, erSel, canGetRange,
                                          lane, startSec, endSec, out, visited, roleNamesByUID);
    }
}

id SpliceKit_mixerBusEffectStackForObject(id object) {
    if (!object) return nil;

    @try {
        SEL localSel = NSSelectorFromString(@"localAudioEffects");
        if ([object respondsToSelector:localSel]) {
            id stack = ((id (*)(id, SEL))objc_msgSend)(object, localSel);
            if (stack) return stack;
        }
    } @catch (NSException *e) {}

    @try {
        SEL aeSel = NSSelectorFromString(@"audioEffectsForIdentifier:");
        if ([object respondsToSelector:aeSel]) {
            id stack = ((id (*)(id, SEL, unsigned long long))objc_msgSend)(object, aeSel, 0ULL);
            if (stack) return stack;
        }
    } @catch (NSException *e) {}

    @try {
        SEL audioEffectsSel = NSSelectorFromString(@"audioEffects");
        if ([object respondsToSelector:audioEffectsSel]) {
            id stack = ((id (*)(id, SEL))objc_msgSend)(object, audioEffectsSel);
            if (stack) return stack;
        }
    } @catch (NSException *e) {}

    return nil;
}

NSArray *SpliceKit_mixerEffectsInStack(id effectStack) {
    if (!effectStack) return @[];
    for (NSString *selectorName in @[@"visibleEffects", @"effects"]) {
        @try {
            SEL sel = NSSelectorFromString(selectorName);
            if (![effectStack respondsToSelector:sel]) continue;
            id effects = ((id (*)(id, SEL))objc_msgSend)(effectStack, sel);
            NSArray *array = SpliceKit_mixerArrayFromContainer(effects);
            if (array) return array;
        } @catch (NSException *e) {}
    }
    return @[];
}

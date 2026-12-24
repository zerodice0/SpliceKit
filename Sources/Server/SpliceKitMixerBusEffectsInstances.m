//
//  SpliceKitMixerBusEffectsInstances.m
//  Tracks and recovers individual managed bus effect instances.
//

#import "SpliceKitMixerBusEffectsInternal.h"

static NSString *SpliceKit_mixerEffectStringValue(id effect, NSString *selectorName) {
    if (!effect || selectorName.length == 0) return @"";
    @try {
        SEL sel = NSSelectorFromString(selectorName);
        if ([effect respondsToSelector:sel]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(effect, sel);
            return value ? [value description] : @"";
        }
    } @catch (NSException *e) {}
    return @"";
}

static BOOL SpliceKit_mixerEffectMatchesManagedEntry(id effect, NSDictionary *entry) {
    if (!effect || !entry) return NO;
    NSString *entryEffectID = [entry[@"effectID"] isKindOfClass:[NSString class]] ? entry[@"effectID"] : @"";
    NSString *entryName = [entry[@"name"] isKindOfClass:[NSString class]] ? entry[@"name"] : @"";
    NSString *effectID = SpliceKit_mixerEffectStringValue(effect, @"effectID");
    if (entryEffectID.length > 0 && effectID.length > 0) {
        return [entryEffectID isEqualToString:effectID];
    }
    NSString *name = SpliceKit_mixerEffectStringValue(effect, @"displayName");
    return entryName.length > 0 && name.length > 0 && [entryName isEqualToString:name];
}

NSDictionary *SpliceKit_mixerRememberManagedInstance(NSMutableDictionary *entry,
                                                            id object,
                                                            id effectStack,
                                                            id effect) {
    if (!entry || !object || !effectStack || !effect) return nil;

    NSString *objectKey = SpliceKit_handlePointerKey(object) ?: @"";
    NSMutableArray *instances = [entry[@"instances"] isKindOfClass:[NSMutableArray class]]
        ? entry[@"instances"]
        : nil;
    if (!instances) {
        instances = [NSMutableArray array];
        entry[@"instances"] = instances;
    }

    if (objectKey.length > 0) {
        for (NSDictionary *instance in [instances copy]) {
            NSString *existingObjectKey = [instance[@"objectKey"] isKindOfClass:[NSString class]]
                ? instance[@"objectKey"]
                : @"";
            if ([existingObjectKey isEqualToString:objectKey]) {
                [instances removeObject:instance];
            }
        }
    }

    NSInteger effectIndex = SpliceKit_mixerIndexOfEffectInStack(effectStack, effect);
    NSMutableDictionary *instance = [NSMutableDictionary dictionary];
    instance[@"objectKey"] = objectKey;
    instance[@"objectHandle"] = SpliceKit_storeHandle(object) ?: @"";
    instance[@"stackKey"] = SpliceKit_handlePointerKey(effectStack) ?: @"";
    instance[@"effectKey"] = SpliceKit_handlePointerKey(effect) ?: @"";
    instance[@"effectHandle"] = SpliceKit_storeHandle(effect) ?: @"";
    instance[@"effectStackHandle"] = SpliceKit_storeHandle(effectStack) ?: @"";
    if (effectIndex != NSNotFound) instance[@"effectIndex"] = @(effectIndex);
    [instances addObject:instance];
    return instance;
}

NSDictionary *SpliceKit_mixerCaptureManagedInstanceAfterApply(NSMutableDictionary *entry,
                                                                     id object,
                                                                     NSUInteger beforeCount) {
    if (!entry || !object) return nil;
    id effectStack = SpliceKit_mixerBusEffectStackForObject(object);
    if (!effectStack) return nil;

    NSArray *effects = SpliceKit_mixerEffectsInStack(effectStack);
    id chosenEffect = nil;
    NSUInteger start = MIN(beforeCount, effects.count);
    for (NSUInteger idx = start; idx < effects.count; idx++) {
        id effect = effects[idx];
        if (SpliceKit_mixerEffectMatchesManagedEntry(effect, entry)) {
            chosenEffect = effect;
            break;
        }
    }
    if (!chosenEffect) {
        for (NSUInteger idx = effects.count; idx > 0; idx--) {
            id effect = effects[idx - 1];
            if (SpliceKit_mixerEffectMatchesManagedEntry(effect, entry)) {
                chosenEffect = effect;
                break;
            }
        }
    }
    if (!chosenEffect) return nil;

    NSDictionary *instance = SpliceKit_mixerRememberManagedInstance(entry, object, effectStack, chosenEffect);
    BOOL enabled = ![entry[@"enabled"] isKindOfClass:[NSNumber class]] || [entry[@"enabled"] boolValue];
    if (!enabled) {
        SEL setEnabledSel = NSSelectorFromString(@"setEnabled:");
        if ([chosenEffect respondsToSelector:setEnabledSel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(chosenEffect, setEnabledSel, NO);
        }
    }
    return instance;
}

static id SpliceKit_mixerCopyEffectSelectorValue(id effect, NSString *selectorName) {
    if (!effect || selectorName.length == 0) return nil;
    @try {
        SEL sel = NSSelectorFromString(selectorName);
        if (![effect respondsToSelector:sel]) return nil;
        id value = ((id (*)(id, SEL))objc_msgSend)(effect, sel);
        if ([value conformsToProtocol:@protocol(NSCopying)]) return [value copy];
        return value;
    } @catch (NSException *e) {}
    return nil;
}

static BOOL SpliceKit_mixerObjectsDiffer(id current, id next) {
    if (current == next) return NO;
    if (!current || !next) return YES;
    @try {
        if ([current respondsToSelector:@selector(isEqual:)]) {
            return ![current isEqual:next];
        }
    } @catch (NSException *e) {}
    return YES;
}

static NSDictionary *SpliceKit_mixerAudioEffectStateSnapshot(id effect) {
    if (!effect) return nil;
    NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
    id effectState = SpliceKit_mixerCopyEffectSelectorValue(effect, @"effectState");
    if (effectState) snapshot[@"effectState"] = effectState;
    id parameterInfoMap = SpliceKit_mixerCopyEffectSelectorValue(effect, @"parameterInfoMap");
    if (parameterInfoMap) snapshot[@"parameterInfoMap"] = parameterInfoMap;
    return snapshot.count > 0 ? snapshot : nil;
}

static BOOL SpliceKit_mixerApplyAudioEffectStateSnapshot(id effect, id effectStack, NSDictionary *snapshot) {
    if (!effect || snapshot.count == 0) return NO;
    BOOL changed = NO;
    @try {
        id effectState = snapshot[@"effectState"];
        SEL setEffectStateSel = NSSelectorFromString(@"setEffectState:");
        if (effectState && [effect respondsToSelector:setEffectStateSel]) {
            id current = SpliceKit_mixerCopyEffectSelectorValue(effect, @"effectState");
            if (SpliceKit_mixerObjectsDiffer(current, effectState)) {
                ((void (*)(id, SEL, id))objc_msgSend)(effect, setEffectStateSel, effectState);
                changed = YES;
            }
        }
    } @catch (NSException *e) {}

    @try {
        id parameterInfoMap = snapshot[@"parameterInfoMap"];
        SEL setParameterInfoMapSel = NSSelectorFromString(@"setParameterInfoMap:");
        if (parameterInfoMap && [effect respondsToSelector:setParameterInfoMapSel]) {
            id current = SpliceKit_mixerCopyEffectSelectorValue(effect, @"parameterInfoMap");
            if (SpliceKit_mixerObjectsDiffer(current, parameterInfoMap)) {
                ((void (*)(id, SEL, id))objc_msgSend)(effect, setParameterInfoMapSel, parameterInfoMap);
                changed = YES;
            }
        }
    } @catch (NSException *e) {}

    if (changed && effectStack) {
        @try {
            SEL postSel = NSSelectorFromString(@"postEffectsChangedNotification");
            if ([effectStack respondsToSelector:postSel]) {
                ((void (*)(id, SEL))objc_msgSend)(effectStack, postSel);
            }
        } @catch (NSException *e) {}
    }
    return changed;
}

static void SpliceKit_mixerSyncManagedBusEntryState(NSMutableDictionary *entry) {
    if (!entry) return;
    id sourceStack = nil;
    NSInteger sourceIndex = NSNotFound;
    id sourceEffect = SpliceKit_mixerFirstManagedEffectInstance(entry, &sourceStack, &sourceIndex);
    NSDictionary *snapshot = SpliceKit_mixerAudioEffectStateSnapshot(sourceEffect);
    if (snapshot.count == 0) return;

    NSMutableArray *instances = [entry[@"instances"] isKindOfClass:[NSMutableArray class]]
        ? entry[@"instances"]
        : nil;
    for (NSDictionary *instance in [instances copy]) {
        NSString *effectHandle = [instance[@"effectHandle"] isKindOfClass:[NSString class]] ? instance[@"effectHandle"] : @"";
        NSString *stackHandle = [instance[@"effectStackHandle"] isKindOfClass:[NSString class]] ? instance[@"effectStackHandle"] : @"";
        id effect = effectHandle.length > 0 ? SpliceKit_resolveHandle(effectHandle) : nil;
        if (!effect || effect == sourceEffect) continue;
        id stack = stackHandle.length > 0 ? SpliceKit_resolveHandle(stackHandle) : nil;
        SpliceKit_mixerApplyAudioEffectStateSnapshot(effect, stack, snapshot);
    }
}

id SpliceKit_mixerFindManagedEffectOnObject(NSMutableDictionary *entry,
                                                   id object,
                                                   id *outStack,
                                                   NSInteger *outEffectIndex) {
    if (!entry || !object) return nil;
    id effectStack = SpliceKit_mixerBusEffectStackForObject(object);
    if (!effectStack) return nil;

    NSArray *effects = SpliceKit_mixerEffectsInStack(effectStack);
    for (NSUInteger idx = 0; idx < effects.count; idx++) {
        id effect = effects[idx];
        if (!SpliceKit_mixerEffectMatchesManagedEntry(effect, entry)) continue;

        SpliceKit_mixerRememberManagedInstance(entry, object, effectStack, effect);
        if (outStack) *outStack = effectStack;
        if (outEffectIndex) *outEffectIndex = (NSInteger)idx;
        return effect;
    }

    return nil;
}

id SpliceKit_mixerTrackedEffectForObject(NSMutableDictionary *entry,
                                                id object,
                                                id *outStack,
                                                NSInteger *outEffectIndex) {
    if (!entry || !object) return nil;
    NSString *objectKey = SpliceKit_handlePointerKey(object) ?: @"";
    NSMutableArray *instances = [entry[@"instances"] isKindOfClass:[NSMutableArray class]]
        ? entry[@"instances"]
        : nil;
    if (!instances) return nil;

    for (NSDictionary *instance in [instances copy]) {
        NSString *instanceObjectKey = [instance[@"objectKey"] isKindOfClass:[NSString class]]
            ? instance[@"objectKey"]
            : @"";
        if (objectKey.length > 0 && ![instanceObjectKey isEqualToString:objectKey]) continue;

        NSString *effectHandle = [instance[@"effectHandle"] isKindOfClass:[NSString class]] ? instance[@"effectHandle"] : @"";
        NSString *stackHandle = [instance[@"effectStackHandle"] isKindOfClass:[NSString class]] ? instance[@"effectStackHandle"] : @"";
        id effect = effectHandle.length > 0 ? SpliceKit_resolveHandle(effectHandle) : nil;
        id stack = stackHandle.length > 0 ? SpliceKit_resolveHandle(stackHandle) : nil;
        NSInteger effectIndex = SpliceKit_mixerIndexOfEffectInStack(stack, effect);
        if (effect && stack && effectIndex != NSNotFound) {
            if (outStack) *outStack = stack;
            if (outEffectIndex) *outEffectIndex = effectIndex;
            return effect;
        }
        [instances removeObject:instance];
    }

    return SpliceKit_mixerFindManagedEffectOnObject(entry, object, outStack, outEffectIndex);
}

id SpliceKit_mixerFirstManagedEffectInstance(NSMutableDictionary *entry,
                                                    id *outStack,
                                                    NSInteger *outEffectIndex) {
    if (!entry) return nil;
    NSMutableArray *instances = [entry[@"instances"] isKindOfClass:[NSMutableArray class]]
        ? entry[@"instances"]
        : nil;
    if (!instances) return nil;

    for (NSDictionary *instance in [instances copy]) {
        NSString *effectHandle = [instance[@"effectHandle"] isKindOfClass:[NSString class]] ? instance[@"effectHandle"] : @"";
        NSString *stackHandle = [instance[@"effectStackHandle"] isKindOfClass:[NSString class]] ? instance[@"effectStackHandle"] : @"";
        id effect = effectHandle.length > 0 ? SpliceKit_resolveHandle(effectHandle) : nil;
        id stack = stackHandle.length > 0 ? SpliceKit_resolveHandle(stackHandle) : nil;
        NSInteger effectIndex = SpliceKit_mixerIndexOfEffectInStack(stack, effect);
        if (effect && stack && effectIndex != NSNotFound) {
            if (outStack) *outStack = stack;
            if (outEffectIndex) *outEffectIndex = effectIndex;
            return effect;
        }
        NSString *objectHandle = [instance[@"objectHandle"] isKindOfClass:[NSString class]] ? instance[@"objectHandle"] : @"";
        id object = objectHandle.length > 0 ? SpliceKit_resolveHandle(objectHandle) : nil;
        id recovered = SpliceKit_mixerFindManagedEffectOnObject(entry, object, outStack, outEffectIndex);
        if (recovered) return recovered;
        [instances removeObject:instance];
    }
    return nil;
}

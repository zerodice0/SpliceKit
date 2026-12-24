//
//  SpliceKitMixerBusEffects.m
//  Registry that keeps role bus effects applied to every clip of a role.
//

#import "SpliceKitServerInternal.h"

static void SpliceKit_mixerAdoptExistingBusEffectsForRole(NSString *role, NSString *scopeKey, NSArray<NSDictionary *> *busTargets);
static id SpliceKit_mixerFirstManagedEffectInstance(NSMutableDictionary *entry,
    id *outStack,
    NSInteger *outEffectIndex);

NSDictionary *SpliceKit_mixerEffectSummary(id effect, NSUInteger index) {
    NSMutableDictionary *summary = [NSMutableDictionary dictionary];
    summary[@"index"] = @(index);
    summary[@"handle"] = effect ? (SpliceKit_storeHandle(effect) ?: @"") : @"";
    summary[@"class"] = effect ? (NSStringFromClass([effect class]) ?: @"") : @"";

    @try {
        SEL displayNameSel = NSSelectorFromString(@"displayName");
        if (effect && [effect respondsToSelector:displayNameSel]) {
            id displayName = ((id (*)(id, SEL))objc_msgSend)(effect, displayNameSel);
            if (displayName) summary[@"name"] = [displayName description];
        }
    } @catch (NSException *e) {}

    @try {
        SEL effectIDSel = NSSelectorFromString(@"effectID");
        if (effect && [effect respondsToSelector:effectIDSel]) {
            id effectID = ((id (*)(id, SEL))objc_msgSend)(effect, effectIDSel);
            if (effectID) summary[@"effectID"] = [effectID description];
        }
    } @catch (NSException *e) {}

    BOOL enabled = YES;
    @try {
        SEL enabledSel = NSSelectorFromString(@"enabled");
        if (effect && [effect respondsToSelector:enabledSel]) {
            enabled = ((BOOL (*)(id, SEL))objc_msgSend)(effect, enabledSel);
        }
    } @catch (NSException *e) {}
    summary[@"enabled"] = @(enabled);

    if (![summary[@"name"] isKindOfClass:[NSString class]] || [summary[@"name"] length] == 0) {
        summary[@"name"] = summary[@"effectID"] ?: summary[@"class"] ?: @"Effect";
    }
    if (![summary[@"effectID"] isKindOfClass:[NSString class]]) {
        summary[@"effectID"] = @"";
    }
    return summary;
}

NSDictionary *SpliceKit_mixerBusTargetSummary(id object, id effectStack) {
    NSMutableDictionary *summary = [NSMutableDictionary dictionary];
    if (object) {
        summary[@"objectHandle"] = SpliceKit_storeHandle(object) ?: @"";
        summary[@"objectClass"] = NSStringFromClass([object class]) ?: @"";
        @try {
            SEL displayNameSel = NSSelectorFromString(@"displayName");
            if ([object respondsToSelector:displayNameSel]) {
                id displayName = ((id (*)(id, SEL))objc_msgSend)(object, displayNameSel);
                if (displayName) summary[@"name"] = [displayName description];
            }
        } @catch (NSException *e) {}
    }
    if (effectStack) {
        summary[@"effectStackHandle"] = SpliceKit_storeHandle(effectStack) ?: @"";
        summary[@"effectStackClass"] = NSStringFromClass([effectStack class]) ?: @"";

        NSArray *effects = SpliceKit_mixerEffectsInStack(effectStack);
        summary[@"effectCount"] = @(effects.count);
        NSMutableArray *effectNames = [NSMutableArray array];
        NSMutableArray *effectSummaries = [NSMutableArray arrayWithCapacity:effects.count];
        for (NSUInteger i = 0; i < effects.count; i++) {
            NSDictionary *effectSummary = SpliceKit_mixerEffectSummary(effects[i], i);
            NSString *name = effectSummary[@"name"];
            if (name.length > 0) [effectNames addObject:name];
            [effectSummaries addObject:effectSummary];
        }
        summary[@"effectNames"] = effectNames;
        summary[@"effects"] = effectSummaries;
    }
    return summary;
}

NSArray<NSDictionary *> *SpliceKit_mixerBusTargetsForRoleObjects(NSArray *roleObjects,
                                                                        BOOL allowObjectFallback) {
    NSMutableArray *targets = [NSMutableArray array];
    NSMutableSet<NSString *> *seenStacks = [NSMutableSet set];

    for (id object in roleObjects) {
        if (!object) continue;
        BOOL collectionBacked = SpliceKit_mixerIsCollectionLike(object);
        if (!collectionBacked && !allowObjectFallback) continue;

        id effectStack = SpliceKit_mixerBusEffectStackForObject(object);
        if (!effectStack) continue;

        NSString *stackKey = SpliceKit_handlePointerKey(effectStack);
        if (stackKey.length > 0 && [seenStacks containsObject:stackKey]) continue;
        if (stackKey.length > 0) [seenStacks addObject:stackKey];

        [targets addObject:@{
            @"object": object,
            @"effectStack": effectStack,
            @"collectionBacked": @(collectionBacked),
        }];
    }

    return targets;
}

static NSMutableDictionary<NSString *, NSMutableArray<NSMutableDictionary *> *> *sMixerManagedBusEffects = nil;
static BOOL sMixerManagedBusReconciling = NO;

NSString *SpliceKit_mixerManagedBusScopeKey(id sequence, id rootObject) {
    NSString *sequenceKey = SpliceKit_handlePointerKey(sequence) ?: @"";
    NSString *rootKey = SpliceKit_handlePointerKey(rootObject) ?: @"";
    if (sequenceKey.length == 0 && rootKey.length == 0) return @"";
    return [NSString stringWithFormat:@"seq:%@|root:%@", sequenceKey, rootKey.length > 0 ? rootKey : sequenceKey];
}

static BOOL SpliceKit_mixerManagedBusEntryMatchesScope(NSDictionary *entry, NSString *scopeKey) {
    NSString *entryScope = [entry[@"scopeKey"] isKindOfClass:[NSString class]] ? entry[@"scopeKey"] : @"";
    return entryScope.length > 0 && scopeKey.length > 0 && [entryScope isEqualToString:scopeKey];
}

static NSMutableDictionary<NSString *, NSMutableArray<NSMutableDictionary *> *> *SpliceKit_mixerManagedBusRegistry(void) {
    if (!sMixerManagedBusEffects) sMixerManagedBusEffects = [NSMutableDictionary dictionary];
    return sMixerManagedBusEffects;
}

NSMutableArray<NSMutableDictionary *> *SpliceKit_mixerManagedBusEntriesForRole(NSString *role, BOOL create) {
    if (role.length == 0) return nil;
    NSMutableDictionary *registry = SpliceKit_mixerManagedBusRegistry();
    NSMutableArray *entries = registry[role];
    if (!entries && create) {
        entries = [NSMutableArray array];
        registry[role] = entries;
    }
    return entries;
}

static NSArray<NSMutableDictionary *> *SpliceKit_mixerManagedBusEntriesForRoleInScope(NSString *role, NSString *scopeKey) {
    NSMutableArray *entries = SpliceKit_mixerManagedBusEntriesForRole(role, NO);
    if (entries.count == 0 || scopeKey.length == 0) return @[];

    NSMutableArray *scoped = [NSMutableArray array];
    for (NSMutableDictionary *entry in [entries copy]) {
        if (SpliceKit_mixerManagedBusEntryMatchesScope(entry, scopeKey)) {
            [scoped addObject:entry];
        }
    }
    return scoped;
}

static BOOL SpliceKit_mixerManagedBusRegistryHasEntriesForScope(NSString *scopeKey) {
    if (scopeKey.length == 0 || sMixerManagedBusEffects.count == 0) return NO;
    for (NSString *role in [[sMixerManagedBusEffects allKeys] copy]) {
        if (SpliceKit_mixerManagedBusEntriesForRoleInScope(role, scopeKey).count > 0) {
            return YES;
        }
    }
    return NO;
}

static NSArray<NSString *> *SpliceKit_mixerManagedBusRolesForScope(NSString *scopeKey) {
    if (scopeKey.length == 0 || sMixerManagedBusEffects.count == 0) return @[];
    NSMutableArray<NSString *> *roles = [NSMutableArray array];
    for (NSString *role in [[[sMixerManagedBusEffects allKeys] copy] sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)]) {
        if (SpliceKit_mixerManagedBusEntriesForRoleInScope(role, scopeKey).count > 0) {
            [roles addObject:role];
        }
    }
    return roles;
}

void SpliceKit_mixerAddManagedBusRolesToRoleOrder(NSMutableOrderedSet *roleOrder, NSString *scopeKey) {
    if (!roleOrder || scopeKey.length == 0) return;
    for (NSString *role in SpliceKit_mixerManagedBusRolesForScope(scopeKey)) {
        if (role.length > 0) [roleOrder addObject:role];
    }
}

void SpliceKit_mixerPruneManagedBusRole(NSString *role) {
    if (role.length == 0 || !sMixerManagedBusEffects) return;
    NSMutableArray *entries = sMixerManagedBusEffects[role];
    if (entries.count == 0) [sMixerManagedBusEffects removeObjectForKey:role];
}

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

NSMutableDictionary *SpliceKit_mixerNewManagedBusEntry(NSString *role,
                                                              NSString *scopeKey,
                                                              NSDictionary *effect) {
    NSString *effectID = [effect[@"effectID"] isKindOfClass:[NSString class]] ? effect[@"effectID"] : @"";
    NSString *name = [effect[@"name"] isKindOfClass:[NSString class]] ? effect[@"name"] : effectID;
    if (name.length == 0) name = @"Effect";

    NSMutableDictionary *entry = [@{
        @"busEffectID": [[NSUUID UUID] UUIDString],
        @"role": role ?: @"",
        @"scopeKey": scopeKey ?: @"",
        @"effectID": effectID ?: @"",
        @"name": name,
        @"enabled": @YES,
        @"instances": [NSMutableArray array],
    } mutableCopy];
    NSMutableArray *entries = SpliceKit_mixerManagedBusEntriesForRole(role, YES);
    [entries addObject:entry];
    return entry;
}

static NSDictionary *SpliceKit_mixerRememberManagedInstance(NSMutableDictionary *entry,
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

BOOL SpliceKit_mixerApplyAudioEffectIDToObjects(NSString *effectID,
                                                       NSArray *targetObjects,
                                                       NSString **outError) {
    if (effectID.length == 0) {
        if (outError) *outError = @"effectID is required";
        return NO;
    }
    if (targetObjects.count == 0) {
        if (outError) *outError = @"No target objects for audio effect";
        return NO;
    }

    Class cmdClass = objc_getClass("FFAddEffectCommand");
    if (!cmdClass) {
        if (outError) *outError = @"FFAddEffectCommand class not found";
        return NO;
    }

    id command = ((id (*)(id, SEL))objc_msgSend)((id)cmdClass, @selector(alloc));
    SEL initSel = NSSelectorFromString(@"initWithEffectID:items:");
    if (![command respondsToSelector:initSel]) {
        if (outError) *outError = @"FFAddEffectCommand does not expose initWithEffectID:items:";
        return NO;
    }
    command = ((id (*)(id, SEL, id, id))objc_msgSend)(command, initSel, effectID, targetObjects);

    Class selMgr = objc_getClass("PESelectionManager");
    id manager = selMgr ? ((id (*)(id, SEL))objc_msgSend)((id)selMgr, @selector(defaultSelectionManager)) : nil;
    if (manager && [manager respondsToSelector:@selector(timelineContext)] &&
        [command respondsToSelector:@selector(setContext:)]) {
        id context = ((id (*)(id, SEL))objc_msgSend)(manager, @selector(timelineContext));
        if (context) ((void (*)(id, SEL, id))objc_msgSend)(command, @selector(setContext:), context);
    }

    if (![command respondsToSelector:@selector(execute)]) {
        if (outError) *outError = @"FFAddEffectCommand does not expose execute";
        return NO;
    }
    BOOL ok = ((BOOL (*)(id, SEL))objc_msgSend)(command, @selector(execute));
    if (!ok && outError) *outError = [NSString stringWithFormat:@"Failed to apply audio effect '%@'", effectID];
    return ok;
}

BOOL SpliceKit_mixerSetEffectEnabledInStack(id effect, id effectStack, BOOL enabled) {
    if (!effect || !effectStack) return NO;
    SEL setEnabledSel = NSSelectorFromString(@"setEnabled:");
    if (![effect respondsToSelector:setEnabledSel]) return NO;

    @try {
        SEL enabledSel = NSSelectorFromString(@"enabled");
        if ([effect respondsToSelector:enabledSel]) {
            BOOL currentEnabled = ((BOOL (*)(id, SEL))objc_msgSend)(effect, enabledSel);
            if (currentEnabled == enabled) return YES;
        }
    } @catch (NSException *e) {}

    @try {
        SEL beginSel = NSSelectorFromString(@"actionBegin:animationHint:deferUpdates:");
        if ([effectStack respondsToSelector:beginSel]) {
            ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(
                effectStack, beginSel, enabled ? @"Enable Audio Effect" : @"Disable Audio Effect", nil, NO);
        }
    } @catch (NSException *e) {}

    ((void (*)(id, SEL, BOOL))objc_msgSend)(effect, setEnabledSel, enabled);

    @try {
        SEL respondSel = NSSelectorFromString(@"_respondToEffectActivationOrEnabledStateChange");
        if ([effect respondsToSelector:respondSel]) {
            ((void (*)(id, SEL))objc_msgSend)(effect, respondSel);
        }
    } @catch (NSException *e) {}

    @try {
        SEL postSel = NSSelectorFromString(@"postEffectsChangedNotification");
        if ([effectStack respondsToSelector:postSel]) {
            ((void (*)(id, SEL))objc_msgSend)(effectStack, postSel);
        }
    } @catch (NSException *e) {}

    @try {
        SEL endSel = NSSelectorFromString(@"actionEnd:save:error:");
        if ([effectStack respondsToSelector:endSel]) {
            id err = nil;
            ((BOOL (*)(id, SEL, id, BOOL, id *))objc_msgSend)(
                effectStack, endSel, enabled ? @"Enable Audio Effect" : @"Disable Audio Effect", YES, &err);
        }
    } @catch (NSException *e) {}
    return YES;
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

BOOL SpliceKit_mixerRemoveEffectFromStackAtIndex(id effectStack, NSInteger effectIndex) {
    if (!effectStack || effectIndex == NSNotFound || effectIndex < 0) return NO;
    BOOL ok = NO;
    @try {
        SEL opRemoveSel = NSSelectorFromString(@"operationRemoveEffectAtIndex:error:");
        if ([effectStack respondsToSelector:opRemoveSel]) {
            id err = nil;
            ok = ((BOOL (*)(id, SEL, NSUInteger, id *))objc_msgSend)(
                effectStack, opRemoveSel, (NSUInteger)effectIndex, &err);
        }
    } @catch (NSException *e) {}

    if (!ok) {
        @try {
            SEL removeSel = NSSelectorFromString(@"removeEffectAtIndex:");
            if ([effectStack respondsToSelector:removeSel]) {
                ((void (*)(id, SEL, NSUInteger))objc_msgSend)(effectStack, removeSel, (NSUInteger)effectIndex);
                ok = YES;
            }
        } @catch (NSException *e) {}
    }

    if (ok) {
        @try {
            SEL postSel = NSSelectorFromString(@"postEffectsChangedNotification");
            if ([effectStack respondsToSelector:postSel]) {
                ((void (*)(id, SEL))objc_msgSend)(effectStack, postSel);
            }
        } @catch (NSException *e) {}
    }
    return ok;
}

void SpliceKit_mixerUpdateObjectAfterBusEffectMutation(id object) {
    if (!object) return;
    id effectStack = SpliceKit_mixerBusEffectStackForObject(object);
    NSArray *effects = SpliceKit_mixerEffectsInStack(effectStack);
    if (effects.count == 0) {
        @try {
            SEL setMixdownSel = NSSelectorFromString(@"setMixdownRoleGroup:");
            if ([object respondsToSelector:setMixdownSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(object, setMixdownSel, nil);
            }
        } @catch (NSException *e) {}
    } else {
        @try {
            SEL updateSel = NSSelectorFromString(@"_updateMixdownRoleGroup");
            if ([object respondsToSelector:updateSel]) {
                ((void (*)(id, SEL))objc_msgSend)(object, updateSel);
            }
        } @catch (NSException *e) {}
    }
}

static id SpliceKit_mixerFindManagedEffectOnObject(NSMutableDictionary *entry,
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

static id SpliceKit_mixerFirstManagedEffectInstance(NSMutableDictionary *entry,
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

static NSSet<NSString *> *SpliceKit_mixerObjectKeysForBusTargets(NSArray<NSDictionary *> *busTargets) {
    NSMutableSet<NSString *> *keys = [NSMutableSet set];
    for (NSDictionary *target in busTargets) {
        NSString *objectKey = SpliceKit_handlePointerKey(target[@"object"]) ?: @"";
        if (objectKey.length > 0) [keys addObject:objectKey];
    }
    return keys;
}

static NSSet<NSString *> *SpliceKit_mixerObjectKeysForManagedEntry(NSDictionary *entry) {
    NSMutableSet<NSString *> *keys = [NSMutableSet set];
    NSArray *instances = [entry[@"instances"] isKindOfClass:[NSArray class]] ? entry[@"instances"] : @[];
    for (NSDictionary *instance in instances) {
        NSString *objectKey = [instance[@"objectKey"] isKindOfClass:[NSString class]] ? instance[@"objectKey"] : @"";
        if (objectKey.length > 0) [keys addObject:objectKey];
    }
    return keys;
}

static BOOL SpliceKit_mixerManagedBusRoleNeedsReconcile(NSString *role,
                                                        NSArray<NSDictionary *> *allClips,
                                                        NSString *scopeKey) {
    NSArray<NSMutableDictionary *> *entries = SpliceKit_mixerManagedBusEntriesForRoleInScope(role, scopeKey);
    if (entries.count == 0) return NO;

    NSArray *roleObjects = SpliceKit_mixerObjectsForRole(allClips, role);
    NSArray<NSDictionary *> *busTargets = SpliceKit_mixerBusTargetsForRoleObjects(roleObjects, NO);
    NSSet<NSString *> *currentObjectKeys = SpliceKit_mixerObjectKeysForBusTargets(busTargets);

    for (NSDictionary *entry in entries) {
        NSSet<NSString *> *trackedObjectKeys = SpliceKit_mixerObjectKeysForManagedEntry(entry);
        if (![trackedObjectKeys isEqualToSet:currentObjectKeys]) {
            return YES;
        }
    }
    return NO;
}

BOOL SpliceKit_mixerManagedBusNeedsReconcile(NSArray<NSDictionary *> *allClips, NSString *scopeKey) {
    if (!SpliceKit_mixerManagedBusRegistryHasEntriesForScope(scopeKey)) return NO;
    for (NSString *role in SpliceKit_mixerManagedBusRolesForScope(scopeKey)) {
        if (SpliceKit_mixerManagedBusRoleNeedsReconcile(role, allClips, scopeKey)) {
            return YES;
        }
    }
    return NO;
}

NSMutableDictionary *SpliceKit_mixerManagedBusEntryForID(NSString *busEffectID,
                                                                NSString **outRole,
                                                                NSUInteger *outEntryIndex) {
    if (busEffectID.length == 0 || !sMixerManagedBusEffects) return nil;
    for (NSString *role in [[sMixerManagedBusEffects allKeys] copy]) {
        NSMutableArray *entries = sMixerManagedBusEffects[role];
        for (NSUInteger idx = 0; idx < entries.count; idx++) {
            NSMutableDictionary *entry = entries[idx];
            NSString *entryID = [entry[@"busEffectID"] isKindOfClass:[NSString class]] ? entry[@"busEffectID"] : @"";
            if ([entryID isEqualToString:busEffectID]) {
                if (outRole) *outRole = role;
                if (outEntryIndex) *outEntryIndex = idx;
                return entry;
            }
        }
    }
    return nil;
}

NSMutableDictionary *SpliceKit_mixerManagedBusEntryForRoleDisplayIndex(NSString *role,
                                                                               NSInteger displayIndex,
                                                                               NSUInteger *outEntryIndex) {
    if (role.length == 0 || displayIndex < 0) return nil;

    id timeline = SpliceKit_getActiveTimelineModule();
    id sequence = nil;
    id rootObject = nil;
    NSMutableArray *allClips = nil;
    NSMutableOrderedSet *roleOrder = nil;
    NSString *snapshotError = nil;
    if (!SpliceKit_mixerBuildRoleSnapshot(timeline, &sequence, &rootObject, &allClips, &roleOrder, &snapshotError)) {
        return nil;
    }

    NSString *scopeKey = SpliceKit_mixerManagedBusScopeKey(sequence, rootObject);
    NSArray<NSMutableDictionary *> *scopedEntries = SpliceKit_mixerManagedBusEntriesForRoleInScope(role, scopeKey);
    if ((NSUInteger)displayIndex >= scopedEntries.count) return nil;

    NSMutableDictionary *entry = scopedEntries[(NSUInteger)displayIndex];
    NSMutableArray *entries = SpliceKit_mixerManagedBusEntriesForRole(role, NO);
    NSUInteger actualIndex = [entries indexOfObjectIdenticalTo:entry];
    if (outEntryIndex) *outEntryIndex = actualIndex == NSNotFound ? (NSUInteger)displayIndex : actualIndex;
    return entry;
}

NSArray<NSDictionary *> *SpliceKit_mixerManagedBusEffectSummariesForRole(NSString *role, NSString *scopeKey) {
    NSArray<NSMutableDictionary *> *entries = SpliceKit_mixerManagedBusEntriesForRoleInScope(role, scopeKey);
    if (entries.count == 0) return @[];

    NSMutableArray *summaries = [NSMutableArray arrayWithCapacity:entries.count];
    for (NSUInteger entryIndex = 0; entryIndex < entries.count; entryIndex++) {
        NSMutableDictionary *entry = entries[entryIndex];
        id stack = nil;
        NSInteger actualEffectIndex = NSNotFound;
        id effect = SpliceKit_mixerFirstManagedEffectInstance(entry, &stack, &actualEffectIndex);

        NSMutableDictionary *summary = effect
            ? [SpliceKit_mixerEffectSummary(effect, actualEffectIndex == NSNotFound ? 0 : (NSUInteger)actualEffectIndex) mutableCopy]
            : [@{
                @"index": @(entryIndex),
                @"handle": @"",
                @"class": @"",
                @"name": [entry[@"name"] isKindOfClass:[NSString class]] ? entry[@"name"] : @"Effect",
                @"effectID": [entry[@"effectID"] isKindOfClass:[NSString class]] ? entry[@"effectID"] : @"",
                @"enabled": [entry[@"enabled"] isKindOfClass:[NSNumber class]] ? entry[@"enabled"] : @YES,
            } mutableCopy];

        summary[@"index"] = @(entryIndex);
        if (actualEffectIndex != NSNotFound) summary[@"actualEffectIndex"] = @(actualEffectIndex);
        summary[@"busEffectID"] = [entry[@"busEffectID"] isKindOfClass:[NSString class]] ? entry[@"busEffectID"] : @"";
        summary[@"managedBus"] = @YES;
        summary[@"role"] = role ?: @"";
        summary[@"scopeKey"] = scopeKey ?: @"";
        summary[@"targetName"] = @"Role Bus";
        if (stack) summary[@"effectStackHandle"] = SpliceKit_storeHandle(stack) ?: @"";
        [summaries addObject:summary];
    }
    return summaries;
}

static void SpliceKit_mixerAdoptExistingBusEffectsForRole(NSString *role,
                                                          NSString *scopeKey,
                                                          NSArray<NSDictionary *> *busTargets) {
    if (role.length == 0 || busTargets.count == 0) return;
    if (SpliceKit_mixerManagedBusEntriesForRoleInScope(role, scopeKey).count > 0) return;

    NSMutableDictionary<NSString *, NSMutableDictionary *> *entryBySlot = [NSMutableDictionary dictionary];
    for (NSDictionary *target in busTargets) {
        id object = target[@"object"];
        id effectStack = target[@"effectStack"];
        NSArray *effects = SpliceKit_mixerEffectsInStack(effectStack);
        for (NSUInteger effectIndex = 0; effectIndex < effects.count; effectIndex++) {
            id effect = effects[effectIndex];
            NSDictionary *effectSummary = SpliceKit_mixerEffectSummary(effect, effectIndex);
            NSString *effectID = [effectSummary[@"effectID"] isKindOfClass:[NSString class]] ? effectSummary[@"effectID"] : @"";
            NSString *name = [effectSummary[@"name"] isKindOfClass:[NSString class]] ? effectSummary[@"name"] : @"";
            NSString *identity = effectID.length > 0 ? effectID : name;
            if (identity.length == 0) identity = NSStringFromClass([effect class]) ?: @"Effect";
            NSString *slotKey = [NSString stringWithFormat:@"%lu:%@", (unsigned long)effectIndex, identity];

            NSMutableDictionary *entry = entryBySlot[slotKey];
            if (!entry) {
                entry = SpliceKit_mixerNewManagedBusEntry(role, scopeKey, effectSummary);
                entry[@"enabled"] = effectSummary[@"enabled"] ?: @YES;
                entry[@"adopted"] = @YES;
                entryBySlot[slotKey] = entry;
            }
            SpliceKit_mixerRememberManagedInstance(entry, object, effectStack, effect);
        }
    }

    NSMutableArray *entries = SpliceKit_mixerManagedBusEntriesForRole(role, NO);
    for (NSMutableDictionary *entry in [[entryBySlot allValues] copy]) {
        NSArray *instances = [entry[@"instances"] isKindOfClass:[NSArray class]] ? entry[@"instances"] : @[];
        if (instances.count < busTargets.count) {
            [entries removeObject:entry];
        }
    }
    SpliceKit_mixerPruneManagedBusRole(role);
}

void SpliceKit_mixerReconcileManagedBusEffects(NSArray<NSDictionary *> *allClips, NSString *scopeKey) {
    if (sMixerManagedBusReconciling || !SpliceKit_mixerManagedBusRegistryHasEntriesForScope(scopeKey)) return;
    sMixerManagedBusReconciling = YES;
    @try {
        for (NSString *role in [[sMixerManagedBusEffects allKeys] copy]) {
            NSArray<NSMutableDictionary *> *entries = SpliceKit_mixerManagedBusEntriesForRoleInScope(role, scopeKey);
            NSArray *roleObjects = SpliceKit_mixerObjectsForRole(allClips, role);
            NSArray<NSDictionary *> *busTargets = SpliceKit_mixerBusTargetsForRoleObjects(roleObjects, NO);

            NSMutableSet<NSString *> *currentObjectKeys = [NSMutableSet set];
            for (NSDictionary *target in busTargets) {
                NSString *objectKey = SpliceKit_handlePointerKey(target[@"object"]);
                if (objectKey.length > 0) [currentObjectKeys addObject:objectKey];
            }

            for (NSMutableDictionary *entry in [entries copy]) {
                NSMutableArray *instances = [entry[@"instances"] isKindOfClass:[NSMutableArray class]]
                    ? entry[@"instances"]
                    : nil;
                if (!instances) {
                    instances = [NSMutableArray array];
                    entry[@"instances"] = instances;
                }

                for (NSDictionary *instance in [instances copy]) {
                    NSString *objectKey = [instance[@"objectKey"] isKindOfClass:[NSString class]] ? instance[@"objectKey"] : @"";
                    if (objectKey.length == 0 || [currentObjectKeys containsObject:objectKey]) continue;

                    NSString *effectHandle = [instance[@"effectHandle"] isKindOfClass:[NSString class]] ? instance[@"effectHandle"] : @"";
                    NSString *stackHandle = [instance[@"effectStackHandle"] isKindOfClass:[NSString class]] ? instance[@"effectStackHandle"] : @"";
                    NSString *objectHandle = [instance[@"objectHandle"] isKindOfClass:[NSString class]] ? instance[@"objectHandle"] : @"";
                    id effect = effectHandle.length > 0 ? SpliceKit_resolveHandle(effectHandle) : nil;
                    id stack = stackHandle.length > 0 ? SpliceKit_resolveHandle(stackHandle) : nil;
                    NSInteger effectIndex = SpliceKit_mixerIndexOfEffectInStack(stack, effect);
                    id object = objectHandle.length > 0 ? SpliceKit_resolveHandle(objectHandle) : nil;
                    if ((!stack || effectIndex == NSNotFound) && object) {
                        effect = SpliceKit_mixerFindManagedEffectOnObject(entry, object, &stack, &effectIndex);
                    }
                    if (stack && effectIndex != NSNotFound) {
                        SpliceKit_mixerRemoveEffectFromStackAtIndex(stack, effectIndex);
                    }
                    SpliceKit_mixerUpdateObjectAfterBusEffectMutation(object);
                    for (NSDictionary *candidate in [instances copy]) {
                        NSString *candidateObjectKey = [candidate[@"objectKey"] isKindOfClass:[NSString class]]
                            ? candidate[@"objectKey"]
                            : @"";
                        if (candidateObjectKey.length == 0 || [candidateObjectKey isEqualToString:objectKey]) {
                            [instances removeObject:candidate];
                        }
                    }
                }

                NSString *effectID = [entry[@"effectID"] isKindOfClass:[NSString class]] ? entry[@"effectID"] : @"";
                BOOL enabled = ![entry[@"enabled"] isKindOfClass:[NSNumber class]] || [entry[@"enabled"] boolValue];
                for (NSDictionary *target in busTargets) {
                    id object = target[@"object"];
                    id stack = nil;
                    NSInteger effectIndex = NSNotFound;
                    id existingEffect = SpliceKit_mixerTrackedEffectForObject(entry, object, &stack, &effectIndex);
                    if (existingEffect && stack) {
                        SpliceKit_mixerSetEffectEnabledInStack(existingEffect, stack, enabled);
                        continue;
                    }

                    id effectStack = target[@"effectStack"];
                    NSUInteger beforeCount = SpliceKit_mixerEffectsInStack(effectStack).count;
                    NSString *applyError = nil;
                    if (!SpliceKit_mixerApplyAudioEffectIDToObjects(effectID, @[object], &applyError)) {
                        SpliceKit_log(@"[Mixer] Failed to reconcile role bus effect %@ for %@: %@",
                                      entry[@"name"] ?: effectID,
                                      role,
                                      applyError ?: @"unknown error");
                        continue;
                    }
                    SpliceKit_mixerCaptureManagedInstanceAfterApply(entry, object, beforeCount);
                    SpliceKit_mixerUpdateObjectAfterBusEffectMutation(object);
                }
            }

            SpliceKit_mixerPruneManagedBusRole(role);
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Mixer] Managed bus reconcile exception: %@", e.reason);
    }
    sMixerManagedBusReconciling = NO;
}

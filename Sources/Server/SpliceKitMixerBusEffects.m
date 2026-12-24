//
//  SpliceKitMixerBusEffects.m
//  Summarizes bus targets and edits their effect stacks.
//

#import "SpliceKitMixerBusEffectsInternal.h"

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

    id timeline = SpliceKit_getActiveTimelineModule();
    id sequence = [timeline respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
    NSString *busy = SpliceKit_openEditError(sequence);
    if (busy) {
        if (outError) *outError = busy;
        return NO;
    }
    for (id object in targetObjects) {
        if (!SpliceKit_mixerBusObjectIsOnSequence(object, sequence)) {
            if (outError) *outError = @"Audio effect target is no longer on the active timeline";
            return NO;
        }
    }

    SEL initSel = NSSelectorFromString(@"initWithEffectID:items:");
    if (![cmdClass instancesRespondToSelector:initSel]) {
        if (outError) *outError = @"FFAddEffectCommand does not expose initWithEffectID:items:";
        return NO;
    }
    typedef id (*InitCommand)(__attribute__((ns_consumed)) id, SEL, id, id) __attribute__((ns_returns_retained));
    id command = ((InitCommand)objc_msgSend)([cmdClass alloc], initSel, effectID, targetObjects);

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

id SpliceKit_mixerBusStackOwner(id stack) {
    return [stack isKindOfClass:objc_getClass("FFEffectStack")]
        ? ((id (*)(id, SEL))objc_msgSend)(stack, @selector(anchoredObject)) : nil;
}

BOOL SpliceKit_mixerBusObjectIsOnSequence(id object, id sequence) {
    return sequence && [object isKindOfClass:objc_getClass("FFAnchoredObject")] &&
        ((id (*)(id, SEL))objc_msgSend)(object, @selector(sequence)) == sequence;
}

static NSString *SpliceKit_mixerSetEffectEnabledInStack(id effect, BOOL enabled, BOOL *changed) {
    SEL enabledSel = @selector(enabled), setEnabledSel = @selector(setEnabled:);
    if (![effect respondsToSelector:enabledSel] || ![effect respondsToSelector:setEnabledSel]) {
        return @"Resolved effect does not support enabling/disabling";
    }
    BOOL currentEnabled = ((BOOL (*)(id, SEL))objc_msgSend)(effect, enabledSel);
    if (currentEnabled == enabled) return nil;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(effect, setEnabledSel, enabled);
    SEL respondSel = @selector(_respondToEffectActivationOrEnabledStateChange);
    if ([effect respondsToSelector:respondSel]) ((void (*)(id, SEL))objc_msgSend)(effect, respondSel);
    *changed = YES;
    return nil;
}

static void SpliceKit_mixerUpdateObjectAfterBusEffectMutation(id object, id stack) {
    if (SpliceKit_mixerEffectsInStack(stack).count == 0) {
        if ([object respondsToSelector:@selector(setMixdownRoleGroup:)]) {
            ((void (*)(id, SEL, id))objc_msgSend)(object, @selector(setMixdownRoleGroup:), nil);
        }
    } else if ([object respondsToSelector:@selector(_updateMixdownRoleGroup)]) {
        ((void (*)(id, SEL))objc_msgSend)(object, @selector(_updateMixdownRoleGroup));
    }
}

static void SpliceKit_mixerPostBusEffectsChanged(id stack) {
    @try {
        if ([stack respondsToSelector:@selector(postEffectsChangedNotification)]) {
            ((void (*)(id, SEL))objc_msgSend)(stack, @selector(postEffectsChangedNotification));
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Mixer] Could not notify bus effect change: %@", e.reason);
    }
}

NSString *SpliceKit_mixerMutateBusEffects(NSArray<NSDictionary *> *changes, NSNumber *enabled) {
    if (changes.count == 0) return nil;
    NSMutableArray *changedStacks = [NSMutableArray arrayWithCapacity:changes.count];
    NSString *name = enabled ? (enabled.boolValue ? @"Enable Audio Effect" : @"Disable Audio Effect") : @"Remove Audio Effect";
    NSString *error = SpliceKit_performTimelineEdit(name, ^NSString *(id timeline, id sequence, id root) {
        for (NSDictionary *change in changes) {
            id stack = change[@"effectStack"];
            id object = change[@"object"] ?: SpliceKit_mixerBusStackOwner(stack);
            id effect = change[@"effect"];
            if (!SpliceKit_mixerBusObjectIsOnSequence(object, sequence) ||
                (SpliceKit_mixerBusStackOwner(stack) != object && SpliceKit_mixerBusEffectStackForObject(object) != stack)) {
                return @"Effect stack is no longer on the active timeline";
            }

            NSArray *allEffects = [stack respondsToSelector:@selector(effects)]
                ? ((id (*)(id, SEL))objc_msgSend)(stack, @selector(effects)) : nil;
            NSUInteger index = [allEffects isKindOfClass:[NSArray class]]
                ? [allEffects indexOfObjectIdenticalTo:effect] : NSNotFound;
            if (index == NSNotFound) return @"Unable to locate effect in its stack";

            if (enabled) {
                BOOL changed = NO;
                NSString *failure = SpliceKit_mixerSetEffectEnabledInStack(effect, enabled.boolValue, &changed);
                if (failure) return failure;
                if (!changed) continue;
            } else {
                SEL removeSel = @selector(operationRemoveEffectAtIndex:error:);
                if (![stack respondsToSelector:removeSel]) return @"Effect stack does not support direct removal";
                NSError *failure = nil;
                if (!((BOOL (*)(id, SEL, NSUInteger, NSError **))objc_msgSend)(stack, removeSel, index, &failure)) {
                    return failure.localizedDescription ?: @"Failed to remove resolved mixer bus effect";
                }
                SpliceKit_mixerUpdateObjectAfterBusEffectMutation(object, stack);
            }
            [changedStacks addObject:stack];
        }
        return nil;
    });
    if (error) return error;

    for (id stack in changedStacks) SpliceKit_mixerPostBusEffectsChanged(stack);
    return nil;
}

NSString *SpliceKit_mixerRefreshBusMixdown(NSArray *objects) {
    NSMutableArray *routingTargets = nil;
    for (id object in objects) {
        if (![object respondsToSelector:@selector(_updateMixdownRoleGroup)]) continue;
        if (!routingTargets) routingTargets = [NSMutableArray array];
        [routingTargets addObject:object];
    }
    NSString *error = nil;
    if (routingTargets.count > 0) {
        error = SpliceKit_performTimelineEdit(@"Update Role Bus", ^NSString *(id timeline, id sequence, id root) {
            for (id object in routingTargets) {
                if (!SpliceKit_mixerBusObjectIsOnSequence(object, sequence)) return @"Audio effect target changed";
                ((void (*)(id, SEL))objc_msgSend)(object, @selector(_updateMixdownRoleGroup));
            }
            return nil;
        });
    }
    for (id object in objects) SpliceKit_mixerPostBusEffectsChanged(SpliceKit_mixerBusEffectStackForObject(object));
    return error;
}

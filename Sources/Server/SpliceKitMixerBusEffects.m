//
//  SpliceKitMixerBusEffects.m
//  Summarizes bus targets and edits their effect stacks.
//

#import "SpliceKitServerInternal.h"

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

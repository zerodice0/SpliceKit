//
//  SpliceKitMixerBusRPC.m
//  mixer.* handlers for role bus effects.
//

#import "SpliceKitServerInternal.h"

// mixer.applyBusEffect — add an audio effect to the collection-backed bus for a role.
// This mirrors FCP's compound-clip behavior: audio on child items flows through the
// parent FFAnchoredCollection.localAudioEffects stack, so the effect is shared after
// the role's contained audio has been grouped by that collection.
NSDictionary *SpliceKit_handleMixerApplyBusEffect(NSDictionary *params) {
    NSString *effectID = [params[@"effectID"] isKindOfClass:[NSString class]] ? params[@"effectID"] : nil;
    NSString *name = [params[@"name"] isKindOfClass:[NSString class]] ? params[@"name"] : nil;
    BOOL dryRun = [params[@"dryRun"] boolValue];
    BOOL allowObjectFallback = [params[@"allowObjectFallback"] boolValue];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            id sequence = nil;
            id rootObject = nil;
            NSMutableArray *allClips = nil;
            NSMutableOrderedSet *roleOrder = nil;
            NSString *snapshotError = nil;
            if (!SpliceKit_mixerBuildRoleSnapshot(timeline, &sequence, &rootObject, &allClips, &roleOrder, &snapshotError)) {
                result = @{@"error": snapshotError ?: @"Unable to inspect mixer roles"};
                return;
            }

            NSInteger index = NSNotFound;
            NSString *role = SpliceKit_mixerRoleFromParams(params, roleOrder, &index);
            if (role.length == 0) {
                result = @{@"error": @"role or index parameter required"};
                return;
            }

            NSDictionary *effect = SpliceKit_resolveEffectDescriptor(effectID.length ? effectID : nil,
                name, SpliceKitEffectScopeAudioBus);
            if (effect[@"error"]) {
                result = effect;
                return;
            }

            NSArray *roleObjects = SpliceKit_mixerObjectsForRole(allClips, role);
            if (roleObjects.count == 0) {
                result = @{@"error": @"No timeline objects found for this mixer role"};
                return;
            }

            NSArray<NSDictionary *> *busTargets = SpliceKit_mixerBusTargetsForRoleObjects(roleObjects, allowObjectFallback);
            if (busTargets.count == 0) {
                result = @{
                    @"error": allowObjectFallback
                        ? @"No audio effect stack found for this mixer role"
                        : @"No collection-backed bus found for this mixer role. This first bus path requires a role-bearing collection or compound clip.",
                    @"role": role,
                    @"roleObjectCount": @(roleObjects.count),
                };
                return;
            }

            NSMutableArray *targetObjects = [NSMutableArray arrayWithCapacity:busTargets.count];
            NSMutableArray *beforeSummaries = [NSMutableArray arrayWithCapacity:busTargets.count];
            for (NSDictionary *target in busTargets) {
                id object = target[@"object"];
                id stack = target[@"effectStack"];
                if (object) [targetObjects addObject:object];
                [beforeSummaries addObject:SpliceKit_mixerBusTargetSummary(object, stack)];
            }

            if (dryRun) {
                result = @{
                    @"ok": @YES,
                    @"dryRun": @YES,
                    @"role": role,
                    @"index": @(index),
                    @"effect": effect,
                    @"busMode": allowObjectFallback ? @"objectFallback" : @"collection",
                    @"busObjectCount": @(busTargets.count),
                    @"targets": beforeSummaries,
                };
                return;
            }

            NSString *scopeKey = SpliceKit_mixerManagedBusScopeKey(sequence, rootObject);
            NSMutableDictionary *managedEntry = SpliceKit_mixerNewManagedBusEntry(role, scopeKey, effect);
            NSMutableDictionary<NSString *, NSNumber *> *beforeCountsByObject = [NSMutableDictionary dictionary];
            for (NSDictionary *target in busTargets) {
                id object = target[@"object"];
                id stack = target[@"effectStack"];
                NSString *objectKey = SpliceKit_handlePointerKey(object);
                if (objectKey.length > 0) {
                    beforeCountsByObject[objectKey] = @(SpliceKit_mixerEffectsInStack(stack).count);
                }
            }

            NSString *applyError = nil;
            BOOL ok = SpliceKit_mixerApplyAudioEffectIDToObjects(effect[@"effectID"], targetObjects, &applyError);
            if (!ok) {
                NSMutableArray *entries = SpliceKit_mixerManagedBusEntriesForRole(role, NO);
                [entries removeObject:managedEntry];
                result = @{
                    @"error": applyError ?: [NSString stringWithFormat:@"Failed to apply audio bus effect '%@'",
                                             effect[@"name"] ?: effect[@"effectID"]],
                    @"role": role,
                    @"effect": effect,
                };
                return;
            }

            NSMutableArray *afterSummaries = [NSMutableArray arrayWithCapacity:busTargets.count];
            for (NSDictionary *target in busTargets) {
                id object = target[@"object"];
                NSString *objectKey = SpliceKit_handlePointerKey(object);
                NSUInteger beforeCount = objectKey.length > 0 ? [beforeCountsByObject[objectKey] unsignedIntegerValue] : 0;
                SpliceKit_mixerCaptureManagedInstanceAfterApply(managedEntry, object, beforeCount);
                SpliceKit_mixerUpdateObjectAfterBusEffectMutation(object);
                [afterSummaries addObject:SpliceKit_mixerBusTargetSummary(object, target[@"effectStack"])];
            }

            result = @{
                @"ok": @YES,
                @"role": role,
                @"index": @(index),
                @"effect": effect,
                @"busEffectID": managedEntry[@"busEffectID"] ?: @"",
                @"busMode": allowObjectFallback ? @"objectFallback" : @"collection",
                @"busObjectCount": @(busTargets.count),
                @"beforeTargets": beforeSummaries,
                @"targets": afterSummaries,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to apply mixer bus effect"};
}

static id SpliceKit_mixerTimelineContext(void) {
    @try {
        Class selMgr = objc_getClass("PESelectionManager");
        id manager = selMgr ? ((id (*)(id, SEL))objc_msgSend)((id)selMgr, @selector(defaultSelectionManager)) : nil;
        if (manager && [manager respondsToSelector:@selector(timelineContext)]) {
            return ((id (*)(id, SEL))objc_msgSend)(manager, @selector(timelineContext));
        }
    } @catch (NSException *e) {}
    return nil;
}

static id SpliceKit_mixerEffectAtIndex(id effectStack, NSInteger effectIndex) {
    if (effectIndex < 0) return nil;
    NSArray *effects = SpliceKit_mixerEffectsInStack(effectStack);
    if ((NSUInteger)effectIndex >= effects.count) return nil;
    return effects[(NSUInteger)effectIndex];
}

static id SpliceKit_mixerEffectStackForEffect(id effect) {
    if (!effect) return nil;
    @try {
        SEL effectStackSel = NSSelectorFromString(@"effectStack");
        if ([effect respondsToSelector:effectStackSel]) {
            return ((id (*)(id, SEL))objc_msgSend)(effect, effectStackSel);
        }
    } @catch (NSException *e) {}
    return nil;
}

NSInteger SpliceKit_mixerIndexOfEffectInStack(id effectStack, id effect) {
    if (!effectStack || !effect) return NSNotFound;
    NSArray *effects = SpliceKit_mixerEffectsInStack(effectStack);
    for (NSUInteger idx = 0; idx < effects.count; idx++) {
        if (effects[idx] == effect) return (NSInteger)idx;
    }
    return NSNotFound;
}

static BOOL SpliceKit_mixerResolveEffectHandleParams(NSDictionary *params,
                                                     id *outEffect,
                                                     id *outStack,
                                                     NSInteger *outIndex,
                                                     NSString **outError) {
    NSString *effectHandle = [params[@"effectHandle"] isKindOfClass:[NSString class]] ? params[@"effectHandle"] : @"";
    if (effectHandle.length == 0) return NO;

    id effect = SpliceKit_resolveHandle(effectHandle);
    if (!effect) {
        if (outError) *outError = [NSString stringWithFormat:@"Effect handle not found: %@", effectHandle];
        return YES;
    }

    NSString *stackHandle = [params[@"effectStackHandle"] isKindOfClass:[NSString class]] ? params[@"effectStackHandle"] : @"";
    id stack = stackHandle.length > 0 ? SpliceKit_resolveHandle(stackHandle) : nil;
    if (!stack) stack = SpliceKit_mixerEffectStackForEffect(effect);
    if (!stack) {
        if (outError) *outError = @"Unable to resolve effect stack for effect handle";
        return YES;
    }

    NSInteger effectIndex = NSNotFound;
    NSNumber *effectIndexNumber = [params[@"effectIndex"] isKindOfClass:[NSNumber class]] ? params[@"effectIndex"] : nil;
    if (effectIndexNumber) effectIndex = [effectIndexNumber integerValue];
    if (effectIndex == NSNotFound) effectIndex = SpliceKit_mixerIndexOfEffectInStack(stack, effect);

    if (outEffect) *outEffect = effect;
    if (outStack) *outStack = stack;
    if (outIndex) *outIndex = effectIndex;
    return YES;
}

static BOOL SpliceKit_mixerBusTargetsFromParams(NSDictionary *params,
                                                BOOL allowObjectFallback,
                                                NSString **outRole,
                                                NSInteger *outIndex,
                                                NSArray<NSDictionary *> **outBusTargets,
                                                NSString **outError) {
    id timeline = SpliceKit_getActiveTimelineModule();
    id sequence = nil;
    id rootObject = nil;
    NSMutableArray *allClips = nil;
    NSMutableOrderedSet *roleOrder = nil;
    NSString *snapshotError = nil;
    if (!SpliceKit_mixerBuildRoleSnapshot(timeline, &sequence, &rootObject, &allClips, &roleOrder, &snapshotError)) {
        if (outError) *outError = snapshotError ?: @"Unable to inspect mixer roles";
        return NO;
    }

    NSInteger index = NSNotFound;
    NSString *role = SpliceKit_mixerRoleFromParams(params, roleOrder, &index);
    if (role.length == 0) {
        if (outError) *outError = @"role or index parameter required";
        return NO;
    }

    NSArray *roleObjects = SpliceKit_mixerObjectsForRole(allClips, role);
    if (roleObjects.count == 0) {
        if (outError) *outError = @"No timeline objects found for this mixer role";
        return NO;
    }

    NSArray<NSDictionary *> *busTargets = SpliceKit_mixerBusTargetsForRoleObjects(roleObjects, allowObjectFallback);
    if (busTargets.count == 0) {
        if (outError) *outError = allowObjectFallback
            ? @"No audio effect stack found for this mixer role"
            : @"No collection-backed bus found for this mixer role";
        return NO;
    }

    if (outRole) *outRole = role;
    if (outIndex) *outIndex = index;
    if (outBusTargets) *outBusTargets = busTargets;
    return YES;
}

static NSArray<NSDictionary *> *SpliceKit_mixerCurrentBusTargetsForManagedEntry(NSMutableDictionary *entry,
                                                                                NSString *role,
                                                                                BOOL allowObjectFallback,
                                                                                NSString **outError) {
    if (!entry || role.length == 0) {
        if (outError) *outError = @"Managed bus effect is missing its role";
        return nil;
    }

    id timeline = SpliceKit_getActiveTimelineModule();
    id sequence = nil;
    id rootObject = nil;
    NSMutableArray *allClips = nil;
    NSMutableOrderedSet *roleOrder = nil;
    NSString *snapshotError = nil;
    if (!SpliceKit_mixerBuildRoleSnapshot(timeline, &sequence, &rootObject, &allClips, &roleOrder, &snapshotError)) {
        if (outError) *outError = snapshotError ?: @"Unable to inspect mixer roles";
        return nil;
    }

    NSString *entryScope = [entry[@"scopeKey"] isKindOfClass:[NSString class]] ? entry[@"scopeKey"] : @"";
    NSString *currentScope = SpliceKit_mixerManagedBusScopeKey(sequence, rootObject);
    if (entryScope.length > 0 && currentScope.length > 0 && ![entryScope isEqualToString:currentScope]) {
        if (outError) *outError = @"Managed bus effect belongs to a different timeline";
        return nil;
    }

    NSArray *roleObjects = SpliceKit_mixerObjectsForRole(allClips, role);
    if (roleObjects.count == 0) {
        if (outError) *outError = @"No timeline objects found for this managed bus role";
        return nil;
    }

    NSArray<NSDictionary *> *busTargets = SpliceKit_mixerBusTargetsForRoleObjects(roleObjects, allowObjectFallback);
    if (busTargets.count == 0) {
        if (outError) *outError = allowObjectFallback
            ? @"No audio effect stack found for this managed bus role"
            : @"No collection-backed bus found for this managed bus role";
        return nil;
    }

    return busTargets;
}

NSDictionary *SpliceKit_handleMixerSetBusEffectEnabled(NSDictionary *params) {
    NSNumber *effectIndexNumber = [params[@"effectIndex"] isKindOfClass:[NSNumber class]] ? params[@"effectIndex"] : nil;
    NSString *busEffectID = [params[@"busEffectID"] isKindOfClass:[NSString class]] ? params[@"busEffectID"] : @"";
    if (!effectIndexNumber && busEffectID.length == 0) return @{@"error": @"effectIndex or busEffectID parameter required"};
    if (!params[@"enabled"]) return @{@"error": @"enabled parameter required"};
    NSInteger effectIndex = effectIndexNumber ? [effectIndexNumber integerValue] : NSNotFound;
    BOOL enabled = [params[@"enabled"] boolValue];
    BOOL allowObjectFallback = [params[@"allowObjectFallback"] boolValue];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *role = nil;
            NSInteger index = NSNotFound;
            NSArray<NSDictionary *> *busTargets = nil;
            NSString *error = nil;
            id handleEffect = nil;
            id handleStack = nil;
            NSInteger handleEffectIndex = NSNotFound;
            if (busEffectID.length > 0) {
                NSString *managedRole = nil;
                NSUInteger managedIndex = NSNotFound;
                NSMutableDictionary *entry = SpliceKit_mixerManagedBusEntryForID(busEffectID, &managedRole, &managedIndex);
                if (!entry) {
                    result = @{@"error": @"Managed bus effect not found", @"busEffectID": busEffectID};
                    return;
                }

                entry[@"enabled"] = @(enabled);
                NSMutableArray *updated = [NSMutableArray array];
                NSString *managedTargetError = nil;
                NSArray<NSDictionary *> *managedTargets = SpliceKit_mixerCurrentBusTargetsForManagedEntry(
                    entry, managedRole, allowObjectFallback, &managedTargetError);
                if (!managedTargets) {
                    result = @{@"error": managedTargetError ?: @"Unable to resolve managed bus targets"};
                    return;
                }

                for (NSDictionary *target in managedTargets) {
                    id object = target[@"object"];
                    id stack = nil;
                    NSInteger trackedIndex = NSNotFound;
                    id effect = SpliceKit_mixerTrackedEffectForObject(entry, object, &stack, &trackedIndex);
                    if (!effect || !stack) continue;
                    if (SpliceKit_mixerSetEffectEnabledInStack(effect, stack, enabled)) {
                        [updated addObject:SpliceKit_mixerBusTargetSummary(object, stack)];
                    }
                }

                result = @{
                    @"ok": @YES,
                    @"role": managedRole ?: @"",
                    @"index": managedIndex == NSNotFound ? @(-1) : @(managedIndex),
                    @"busEffectID": busEffectID,
                    @"enabled": @(enabled),
                    @"busObjectCount": @(updated.count),
                    @"targets": updated,
                };
                return;
            }

            if (SpliceKit_mixerResolveEffectHandleParams(params, &handleEffect, &handleStack, &handleEffectIndex, &error)) {
                if (!handleEffect || !handleStack) {
                    result = @{@"error": error ?: @"Unable to resolve mixer bus effect handle"};
                    return;
                }

                if (!SpliceKit_mixerSetEffectEnabledInStack(handleEffect, handleStack, enabled)) {
                    result = @{@"error": @"Resolved effect does not support enabling/disabling"};
                    return;
                }

                result = @{
                    @"ok": @YES,
                    @"effectIndex": @(handleEffectIndex),
                    @"enabled": @(enabled),
                    @"busObjectCount": @1,
                    @"effect": SpliceKit_mixerEffectSummary(handleEffect,
                                                            handleEffectIndex == NSNotFound ? 0 : (NSUInteger)handleEffectIndex),
                    @"targets": @[SpliceKit_mixerBusTargetSummary(nil, handleStack)],
                };
                return;
            }

            if (!SpliceKit_mixerBusTargetsFromParams(params, allowObjectFallback, &role, &index, &busTargets, &error)) {
                result = @{@"error": error ?: @"Unable to resolve mixer bus"};
                return;
            }

            NSUInteger managedIndex = NSNotFound;
            NSMutableDictionary *managedEntry = SpliceKit_mixerManagedBusEntryForRoleDisplayIndex(role, effectIndex, &managedIndex);
            if (managedEntry) {
                managedEntry[@"enabled"] = @(enabled);
                NSMutableArray *updated = [NSMutableArray array];
                NSString *managedTargetError = nil;
                NSArray<NSDictionary *> *managedTargets = SpliceKit_mixerCurrentBusTargetsForManagedEntry(
                    managedEntry, role, allowObjectFallback, &managedTargetError);
                if (!managedTargets) {
                    result = @{@"error": managedTargetError ?: @"Unable to resolve managed bus targets"};
                    return;
                }

                for (NSDictionary *target in managedTargets) {
                    id object = target[@"object"];
                    id stack = nil;
                    NSInteger trackedIndex = NSNotFound;
                    id effect = SpliceKit_mixerTrackedEffectForObject(managedEntry, object, &stack, &trackedIndex);
                    if (!effect || !stack) continue;
                    if (SpliceKit_mixerSetEffectEnabledInStack(effect, stack, enabled)) {
                        [updated addObject:SpliceKit_mixerBusTargetSummary(object, stack)];
                    }
                }

                result = @{
                    @"ok": @YES,
                    @"role": role ?: @"",
                    @"index": managedIndex == NSNotFound ? @(-1) : @(managedIndex),
                    @"busEffectID": [managedEntry[@"busEffectID"] isKindOfClass:[NSString class]] ? managedEntry[@"busEffectID"] : @"",
                    @"enabled": @(enabled),
                    @"busObjectCount": @(updated.count),
                    @"targets": updated,
                };
                return;
            }

            NSMutableArray *updated = [NSMutableArray array];
            for (NSDictionary *target in busTargets) {
                id stack = target[@"effectStack"];
                id effect = SpliceKit_mixerEffectAtIndex(stack, effectIndex);
                if (!stack || !effect) continue;

                if (SpliceKit_mixerSetEffectEnabledInStack(effect, stack, enabled)) {
                    [updated addObject:SpliceKit_mixerBusTargetSummary(target[@"object"], stack)];
                }
            }

            if (updated.count == 0) {
                result = @{@"error": @"No bus effect found at that index", @"effectIndex": @(effectIndex)};
                return;
            }

            result = @{
                @"ok": @YES,
                @"role": role,
                @"index": @(index),
                @"effectIndex": @(effectIndex),
                @"enabled": @(enabled),
                @"busObjectCount": @(updated.count),
                @"targets": updated,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to set mixer bus effect enabled state"};
}

NSDictionary *SpliceKit_handleMixerRemoveBusEffect(NSDictionary *params) {
    NSNumber *effectIndexNumber = [params[@"effectIndex"] isKindOfClass:[NSNumber class]] ? params[@"effectIndex"] : nil;
    NSString *busEffectID = [params[@"busEffectID"] isKindOfClass:[NSString class]] ? params[@"busEffectID"] : @"";
    if (!effectIndexNumber && busEffectID.length == 0) return @{@"error": @"effectIndex or busEffectID parameter required"};
    NSInteger effectIndex = effectIndexNumber ? [effectIndexNumber integerValue] : NSNotFound;
    BOOL allowObjectFallback = [params[@"allowObjectFallback"] boolValue];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *role = nil;
            NSInteger index = NSNotFound;
            NSArray<NSDictionary *> *busTargets = nil;
            NSString *error = nil;
            id handleEffect = nil;
            id handleStack = nil;
            NSInteger handleEffectIndex = NSNotFound;
            if (busEffectID.length > 0) {
                NSString *managedRole = nil;
                NSUInteger managedIndex = NSNotFound;
                NSMutableDictionary *entry = SpliceKit_mixerManagedBusEntryForID(busEffectID, &managedRole, &managedIndex);
                if (!entry) {
                    result = @{@"error": @"Managed bus effect not found", @"busEffectID": busEffectID};
                    return;
                }

                NSMutableArray *updated = [NSMutableArray array];
                NSString *managedTargetError = nil;
                NSArray<NSDictionary *> *managedTargets = SpliceKit_mixerCurrentBusTargetsForManagedEntry(
                    entry, managedRole, allowObjectFallback, &managedTargetError);
                if (!managedTargets) {
                    result = @{@"error": managedTargetError ?: @"Unable to resolve managed bus targets"};
                    return;
                }

                for (NSDictionary *target in managedTargets) {
                    id object = target[@"object"];
                    id stack = nil;
                    NSInteger trackedIndex = NSNotFound;
                    id effect = SpliceKit_mixerTrackedEffectForObject(entry, object, &stack, &trackedIndex);
                    if (stack && effect && trackedIndex != NSNotFound &&
                        SpliceKit_mixerRemoveEffectFromStackAtIndex(stack, trackedIndex)) {
                        [updated addObject:SpliceKit_mixerBusTargetSummary(object, stack)];
                    }
                    SpliceKit_mixerUpdateObjectAfterBusEffectMutation(object);
                }

                NSMutableArray *entries = SpliceKit_mixerManagedBusEntriesForRole(managedRole, NO);
                [entries removeObject:entry];
                SpliceKit_mixerPruneManagedBusRole(managedRole);

                result = @{
                    @"ok": @YES,
                    @"role": managedRole ?: @"",
                    @"index": managedIndex == NSNotFound ? @(-1) : @(managedIndex),
                    @"busEffectID": busEffectID,
                    @"busObjectCount": @(updated.count),
                    @"targets": updated,
                };
                return;
            }

            if (SpliceKit_mixerResolveEffectHandleParams(params, &handleEffect, &handleStack, &handleEffectIndex, &error)) {
                if (!handleEffect || !handleStack) {
                    result = @{@"error": error ?: @"Unable to resolve mixer bus effect handle"};
                    return;
                }
                if (handleEffectIndex == NSNotFound) {
                    result = @{@"error": @"Unable to locate effect in its stack"};
                    return;
                }

                if (!SpliceKit_mixerRemoveEffectFromStackAtIndex(handleStack, handleEffectIndex)) {
                    result = @{@"error": @"Failed to remove resolved mixer bus effect"};
                    return;
                }

                result = @{
                    @"ok": @YES,
                    @"effectIndex": @(handleEffectIndex),
                    @"busObjectCount": @1,
                    @"targets": @[SpliceKit_mixerBusTargetSummary(nil, handleStack)],
                };
                return;
            }

            if (!SpliceKit_mixerBusTargetsFromParams(params, allowObjectFallback, &role, &index, &busTargets, &error)) {
                result = @{@"error": error ?: @"Unable to resolve mixer bus"};
                return;
            }

            NSUInteger managedIndex = NSNotFound;
            NSMutableDictionary *managedEntry = SpliceKit_mixerManagedBusEntryForRoleDisplayIndex(role, effectIndex, &managedIndex);
            if (managedEntry) {
                NSMutableArray *updated = [NSMutableArray array];
                NSString *managedTargetError = nil;
                NSArray<NSDictionary *> *managedTargets = SpliceKit_mixerCurrentBusTargetsForManagedEntry(
                    managedEntry, role, allowObjectFallback, &managedTargetError);
                if (!managedTargets) {
                    result = @{@"error": managedTargetError ?: @"Unable to resolve managed bus targets"};
                    return;
                }

                for (NSDictionary *target in managedTargets) {
                    id object = target[@"object"];
                    id stack = nil;
                    NSInteger trackedIndex = NSNotFound;
                    id effect = SpliceKit_mixerTrackedEffectForObject(managedEntry, object, &stack, &trackedIndex);
                    if (stack && effect && trackedIndex != NSNotFound &&
                        SpliceKit_mixerRemoveEffectFromStackAtIndex(stack, trackedIndex)) {
                        [updated addObject:SpliceKit_mixerBusTargetSummary(object, stack)];
                    }
                    SpliceKit_mixerUpdateObjectAfterBusEffectMutation(object);
                }

                NSMutableArray *entries = SpliceKit_mixerManagedBusEntriesForRole(role, NO);
                [entries removeObject:managedEntry];
                SpliceKit_mixerPruneManagedBusRole(role);

                result = @{
                    @"ok": @YES,
                    @"role": role ?: @"",
                    @"index": managedIndex == NSNotFound ? @(-1) : @(managedIndex),
                    @"busEffectID": [managedEntry[@"busEffectID"] isKindOfClass:[NSString class]] ? managedEntry[@"busEffectID"] : @"",
                    @"busObjectCount": @(updated.count),
                    @"targets": updated,
                };
                return;
            }

            NSMutableArray *updated = [NSMutableArray array];
            for (NSDictionary *target in busTargets) {
                id stack = target[@"effectStack"];
                id effect = SpliceKit_mixerEffectAtIndex(stack, effectIndex);
                if (!stack || !effect) continue;

                if (SpliceKit_mixerRemoveEffectFromStackAtIndex(stack, effectIndex)) {
                    [updated addObject:SpliceKit_mixerBusTargetSummary(target[@"object"], stack)];
                }
            }

            if (updated.count == 0) {
                result = @{@"error": @"No bus effect found at that index", @"effectIndex": @(effectIndex)};
                return;
            }

            result = @{
                @"ok": @YES,
                @"role": role,
                @"index": @(index),
                @"effectIndex": @(effectIndex),
                @"busObjectCount": @(updated.count),
                @"targets": updated,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to remove mixer bus effect"};
}

NSDictionary *SpliceKit_handleMixerOpenBusEffect(NSDictionary *params) {
    NSNumber *effectIndexNumber = [params[@"effectIndex"] isKindOfClass:[NSNumber class]] ? params[@"effectIndex"] : nil;
    NSString *busEffectID = [params[@"busEffectID"] isKindOfClass:[NSString class]] ? params[@"busEffectID"] : @"";
    NSString *effectHandleParam = [params[@"effectHandle"] isKindOfClass:[NSString class]] ? params[@"effectHandle"] : @"";
    if (!effectIndexNumber && busEffectID.length == 0 && effectHandleParam.length == 0) {
        return @{@"error": @"effectIndex, effectHandle, or busEffectID parameter required"};
    }
    NSInteger effectIndex = effectIndexNumber ? [effectIndexNumber integerValue] : NSNotFound;
    BOOL allowObjectFallback = [params[@"allowObjectFallback"] boolValue];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *role = nil;
            NSInteger index = NSNotFound;
            NSArray<NSDictionary *> *busTargets = nil;
            NSString *error = nil;
            id effect = nil;
            id sourceStack = nil;
            NSInteger resolvedEffectIndex = effectIndex;
            id handleEffect = nil;
            id handleStack = nil;
            NSInteger handleEffectIndex = NSNotFound;
            if (SpliceKit_mixerResolveEffectHandleParams(params, &handleEffect, &handleStack, &handleEffectIndex, &error)) {
                if (!handleEffect || !handleStack) {
                    result = @{@"error": error ?: @"Unable to resolve mixer bus effect handle"};
                    return;
                }
                effect = handleEffect;
                sourceStack = handleStack;
                if (handleEffectIndex != NSNotFound) resolvedEffectIndex = handleEffectIndex;
            } else if (busEffectID.length > 0) {
                NSString *managedRole = nil;
                NSMutableDictionary *entry = SpliceKit_mixerManagedBusEntryForID(busEffectID, &managedRole, NULL);
                if (!entry) {
                    result = @{@"error": @"Managed bus effect not found", @"busEffectID": busEffectID};
                    return;
                }
                role = managedRole;
                NSString *managedTargetError = nil;
                NSArray<NSDictionary *> *managedTargets = SpliceKit_mixerCurrentBusTargetsForManagedEntry(
                    entry, managedRole, allowObjectFallback, &managedTargetError);
                if (!managedTargets) {
                    result = @{@"error": managedTargetError ?: @"Unable to resolve managed bus targets"};
                    return;
                }
                for (NSDictionary *target in managedTargets) {
                    effect = SpliceKit_mixerTrackedEffectForObject(entry, target[@"object"], &sourceStack, &resolvedEffectIndex);
                    if (effect) break;
                }
            } else {
                if (!SpliceKit_mixerBusTargetsFromParams(params, allowObjectFallback, &role, &index, &busTargets, &error)) {
                    result = @{@"error": error ?: @"Unable to resolve mixer bus"};
                    return;
                }

                NSUInteger managedIndex = NSNotFound;
                NSMutableDictionary *managedEntry = SpliceKit_mixerManagedBusEntryForRoleDisplayIndex(role, effectIndex, &managedIndex);
                if (managedEntry) {
                    NSString *managedTargetError = nil;
                    NSArray<NSDictionary *> *managedTargets = SpliceKit_mixerCurrentBusTargetsForManagedEntry(
                        managedEntry, role, allowObjectFallback, &managedTargetError);
                    if (!managedTargets) {
                        result = @{@"error": managedTargetError ?: @"Unable to resolve managed bus targets"};
                        return;
                    }
                    for (NSDictionary *target in managedTargets) {
                        effect = SpliceKit_mixerTrackedEffectForObject(managedEntry, target[@"object"], &sourceStack, &resolvedEffectIndex);
                        if (effect) break;
                    }
                    index = managedIndex == NSNotFound ? NSNotFound : (NSInteger)managedIndex;
                } else {
                    for (NSDictionary *target in busTargets) {
                        sourceStack = target[@"effectStack"];
                        effect = SpliceKit_mixerEffectAtIndex(sourceStack, effectIndex);
                        if (effect) break;
                    }
                }
            }
            if (!effect) {
                result = @{@"error": @"No bus effect found at that index", @"effectIndex": @(effectIndex)};
                return;
            }

            Class editorClass = objc_getClass("FFAudioEffectEditorWindowController");
            if (!editorClass || ![editorClass respondsToSelector:NSSelectorFromString(@"showWindowControllerForEffect:context:")]) {
                result = @{@"error": @"FCP audio effect editor window controller is unavailable"};
                return;
            }

            id context = SpliceKit_mixerTimelineContext();
            if (!context) {
                result = @{@"error": @"No timeline context available for audio effect editor"};
                return;
            }

            ((void (*)(id, SEL, id, id))objc_msgSend)(
                (id)editorClass,
                NSSelectorFromString(@"showWindowControllerForEffect:context:"),
                effect,
                context);

            result = @{
                @"ok": @YES,
                @"role": role ?: @"",
                @"index": index == NSNotFound ? @(-1) : @(index),
                @"effectIndex": @(resolvedEffectIndex),
                @"effect": SpliceKit_mixerEffectSummary(effect, resolvedEffectIndex == NSNotFound ? 0 : (NSUInteger)resolvedEffectIndex),
                @"effectStackHandle": sourceStack ? (SpliceKit_storeHandle(sourceStack) ?: @"") : @"",
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to open mixer bus effect editor"};
}

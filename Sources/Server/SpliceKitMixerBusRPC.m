//
//  SpliceKitMixerBusRPC.m
//  Resolves mixer bus targets, applies effects, and opens effect editors.
//

#import "SpliceKitMixerBusRPCInternal.h"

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

            NSMutableArray *priorEffects = [NSMutableArray arrayWithCapacity:busTargets.count];
            for (NSDictionary *target in busTargets) {
                [priorEffects addObject:[SpliceKit_mixerEffectsInStack(target[@"effectStack"]) copy]];
            }

            NSString *busy = SpliceKit_openEditError(sequence);
            if (busy) { result = @{@"error": busy}; return; }
            id undoHandler = [sequence respondsToSelector:@selector(undoHandler)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(undoHandler)) : nil;
            NSUndoManager *undo = [undoHandler respondsToSelector:@selector(undoManager)]
                ? ((id (*)(id, SEL))objc_msgSend)(undoHandler, @selector(undoManager)) : nil;
            if (!undo.isUndoRegistrationEnabled) {
                result = @{@"error": @"Cannot group bus effect application into one undo step"};
                return;
            }

            // The command takes its own library lock; only group the undo registrations here.
            NSMutableDictionary *managedEntry = nil;
            [undo beginUndoGrouping];
            @try {
                NSString *applyError = nil;
                if (!SpliceKit_mixerApplyAudioEffectIDToObjects(effect[@"effectID"], targetObjects, &applyError)) {
                    result = @{
                        @"error": applyError ?: [NSString stringWithFormat:@"Failed to apply audio bus effect '%@'",
                                                 effect[@"name"] ?: effect[@"effectID"]],
                        @"role": role,
                        @"effect": effect,
                    };
                    return;
                }

                NSString *scopeKey = SpliceKit_mixerManagedBusScopeKey(sequence, rootObject);
                managedEntry = SpliceKit_mixerNewManagedBusEntry(role, scopeKey, effect);
                managedEntry[@"allowObjectFallback"] = @(allowObjectFallback);
                BOOL capturedAll = YES;
                for (NSUInteger i = 0; i < targetObjects.count; i++) {
                    if (!SpliceKit_mixerCaptureManagedInstanceAfterApply(managedEntry, targetObjects[i], priorEffects[i])) {
                        capturedAll = NO;
                        SpliceKit_log(@"[Mixer] Could not identify newly applied role bus effect %@", effect[@"effectID"]);
                    }
                }
                @try {
                    NSString *mixdownError = SpliceKit_mixerRefreshBusMixdown(targetObjects);
                    if (mixdownError) SpliceKit_log(@"[Mixer] Could not refresh role bus routing: %@", mixdownError);
                    if (capturedAll) SpliceKit_mixerReconcileManagedBusEffects(allClips, sequence, rootObject);
                } @catch (NSException *e) {
                    SpliceKit_log(@"[Mixer] Could not refresh applied bus effect: %@", e.reason);
                }
                [undo setActionName:@"Apply Audio Effect"];
            } @finally {
                [undo endUndoGrouping];
            }

            NSMutableArray *afterSummaries = [NSMutableArray arrayWithCapacity:targetObjects.count];
            for (id object in targetObjects) {
                [afterSummaries addObject:SpliceKit_mixerBusTargetSummary(object, SpliceKit_mixerBusEffectStackForObject(object))];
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

id SpliceKit_mixerEffectAtIndex(id effectStack, NSInteger effectIndex) {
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

BOOL SpliceKit_mixerResolveEffectHandleParams(NSDictionary *params,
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

    NSString *stackHandle = SpliceKit_jsonString(params[@"effectStackHandle"]);
    if (params[@"effectStackHandle"] && !stackHandle.length) {
        if (outError) *outError = @"effectStackHandle must be a nonempty string";
        return YES;
    }
    id stack = stackHandle.length ? SpliceKit_resolveHandle(stackHandle) : SpliceKit_mixerEffectStackForEffect(effect);
    if (!stack) {
        if (outError) *outError = @"Unable to resolve effect stack for effect handle";
        return YES;
    }

    NSInteger effectIndex = SpliceKit_mixerIndexOfEffectInStack(stack, effect);
    if (effectIndex == NSNotFound) {
        NSArray *effects = [stack isKindOfClass:objc_getClass("FFEffectStack")]
            ? ((id (*)(id, SEL))objc_msgSend)(stack, @selector(effects)) : nil;
        if ([effects isKindOfClass:[NSArray class]]) effectIndex = (NSInteger)[effects indexOfObjectIdenticalTo:effect];
    }
    if (effectIndex == NSNotFound) {
        if (outError) *outError = @"Resolved effect is not in the requested stack";
        return YES;
    }

    if (outEffect) *outEffect = effect;
    if (outStack) *outStack = stack;
    if (outIndex) *outIndex = effectIndex;
    return YES;
}

BOOL SpliceKit_mixerBusTargetsFromParams(NSDictionary *params,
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

NSArray<NSDictionary *> *SpliceKit_mixerCurrentBusTargetsForManagedEntry(NSMutableDictionary *entry,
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

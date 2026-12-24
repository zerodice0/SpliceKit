//
//  SpliceKitMixerBusEffectsManaged.m
//  Maintains the managed role bus registry and reconciles it with timeline targets.
//

#import "SpliceKitMixerBusEffectsInternal.h"

static void SpliceKit_mixerAdoptExistingBusEffectsForRole(NSString *role, NSString *scopeKey, NSArray<NSDictionary *> *busTargets);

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

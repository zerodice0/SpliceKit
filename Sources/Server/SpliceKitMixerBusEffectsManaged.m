//
//  SpliceKitMixerBusEffectsManaged.m
//  Maintains the managed role bus registry and reconciles it with timeline targets.
//

#import "SpliceKitMixerBusEffectsInternal.h"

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

NSMutableArray<NSMutableDictionary *> *SpliceKit_mixerManagedBusEntriesForRole(NSString *role, BOOL create) {
    if (role.length == 0) return nil;
    NSMutableArray *entries = sMixerManagedBusEffects[role];
    if (!entries && create) {
        if (!sMixerManagedBusEffects) sMixerManagedBusEffects = [NSMutableDictionary dictionary];
        entries = [NSMutableArray array];
        sMixerManagedBusEffects[role] = entries;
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

static void SpliceKit_mixerReconcileManagedBusEntry(NSMutableDictionary *entry, NSArray *targets, id sequence) {
    NSArray *tracked = SpliceKit_mixerTrackedBusObjects(entry);
    NSHashTable *current = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    for (NSDictionary *target in targets) [current addObject:target[@"object"]];

    NSMutableArray *removals = [NSMutableArray array];
    NSMutableArray *departed = [NSMutableArray array];
    for (id object in tracked) {
        if ([current containsObject:object]) continue;
        [departed addObject:object];
        if (!SpliceKit_mixerBusObjectIsOnSequence(object, sequence)) continue;
        id stack = nil;
        id effect = SpliceKit_mixerTrackedEffectForObject(entry, object, &stack, NULL);
        if (effect) [removals addObject:@{@"object": object, @"effectStack": stack, @"effect": effect}];
    }
    NSString *error = SpliceKit_mixerMutateBusEffects(removals, nil);
    if (error) {
        SpliceKit_log(@"[Mixer] Could not remove effects from departed role bus targets: %@", error);
        return;
    }
    for (id object in departed) SpliceKit_mixerForgetManagedInstance(entry, object);

    NSMutableArray *addedObjects = [NSMutableArray array];
    NSMutableArray *before = [NSMutableArray array];
    for (NSDictionary *target in targets) {
        id object = target[@"object"];
        if ([tracked indexOfObjectIdenticalTo:object] != NSNotFound) continue;
        [addedObjects addObject:object];
        [before addObject:[SpliceKit_mixerEffectsInStack(target[@"effectStack"]) copy]];
    }
    if (addedObjects.count == 0) return;

    if (!SpliceKit_mixerApplyAudioEffectIDToObjects(entry[@"effectID"], addedObjects, &error)) {
        SpliceKit_log(@"[Mixer] Could not add effects to new role bus targets: %@", error);
        return;
    }

    NSMutableArray *disable = [NSMutableArray array];
    for (NSUInteger i = 0; i < addedObjects.count; i++) {
        id object = addedObjects[i];
        if (!SpliceKit_mixerCaptureManagedInstanceAfterApply(entry, object, before[i])) {
            SpliceKit_log(@"[Mixer] Could not identify newly applied role bus effect %@", entry[@"effectID"]);
            continue;
        }
        if (![entry[@"enabled"] boolValue]) {
            id stack = nil;
            id effect = SpliceKit_mixerTrackedEffectForObject(entry, object, &stack, NULL);
            if (effect) [disable addObject:@{@"object": object, @"effectStack": stack, @"effect": effect}];
        }
    }
    error = SpliceKit_mixerMutateBusEffects(disable, @NO);
    if (error) SpliceKit_log(@"[Mixer] Could not disable newly applied role bus effects: %@", error);
    error = SpliceKit_mixerRefreshBusMixdown(addedObjects);
    if (error) SpliceKit_log(@"[Mixer] Could not refresh role bus routing: %@", error);
}

void SpliceKit_mixerReconcileManagedBusEffects(NSArray<NSDictionary *> *allClips, id sequence, id root) {
    NSString *scopeKey = SpliceKit_mixerManagedBusScopeKey(sequence, root);
    if (sMixerManagedBusReconciling || SpliceKit_openEditError(sequence) ||
        !SpliceKit_mixerManagedBusRegistryHasEntriesForScope(scopeKey)) return;
    sMixerManagedBusReconciling = YES;
    @try {
        for (NSString *role in SpliceKit_mixerManagedBusRolesForScope(scopeKey)) {
            NSArray *objects = SpliceKit_mixerObjectsForRole(allClips, role);
            for (NSMutableDictionary *entry in SpliceKit_mixerManagedBusEntriesForRoleInScope(role, scopeKey)) {
                NSArray *targets = SpliceKit_mixerBusTargetsForRoleObjects(objects, [entry[@"allowObjectFallback"] boolValue]);
                SpliceKit_mixerReconcileManagedBusEntry(entry, targets, sequence);
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Mixer] Managed bus reconcile exception: %@", e.reason);
    } @finally {
        sMixerManagedBusReconciling = NO;
    }
}

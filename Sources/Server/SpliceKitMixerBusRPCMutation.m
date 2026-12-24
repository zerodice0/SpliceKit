//
//  SpliceKitMixerBusRPCMutation.m
//  Enables, disables, and removes mixer bus effects.
//

#import "SpliceKitMixerBusRPCInternal.h"

static NSMutableArray<NSDictionary *> *SpliceKit_mixerManagedEffectChanges(NSMutableDictionary *entry, id sequence) {
    NSMutableArray *changes = [NSMutableArray array];
    for (id object in SpliceKit_mixerTrackedBusObjects(entry)) {
        if (!SpliceKit_mixerBusObjectIsOnSequence(object, sequence)) continue;
        id stack = nil;
        id effect = SpliceKit_mixerTrackedEffectForObject(entry, object, &stack, NULL);
        if (effect) [changes addObject:@{@"object": object, @"effectStack": stack, @"effect": effect}];
    }
    return changes;
}

static NSDictionary *SpliceKit_mixerChangeBusEffect(NSDictionary *params, NSNumber *enabled) {
    NSString *busEffectID = SpliceKit_jsonString(params[@"busEffectID"]);
    NSString *effectHandle = SpliceKit_jsonString(params[@"effectHandle"]);
    NSNumber *effectIndexNumber = SpliceKit_jsonNumber(params[@"effectIndex"]);
    if ((params[@"busEffectID"] && !busEffectID.length) || (params[@"effectHandle"] && !effectHandle.length) ||
        (params[@"effectIndex"] && (!effectIndexNumber || effectIndexNumber.doubleValue < 0 ||
            effectIndexNumber.doubleValue >= (double)NSIntegerMax ||
            effectIndexNumber.doubleValue != floor(effectIndexNumber.doubleValue)))) {
        return @{@"error": @"Invalid bus effect ID, handle, or index"};
    }
    if (!effectIndexNumber && !effectHandle.length && !busEffectID.length) {
        return @{@"error": @"effectIndex, effectHandle, or busEffectID parameter required"};
    }
    NSNumber *fallback = SpliceKit_jsonNumber(params[@"allowObjectFallback"]);
    if (params[@"allowObjectFallback"] && !fallback) return @{@"error": @"allowObjectFallback must be a Boolean"};
    NSInteger effectIndex = effectIndexNumber ? effectIndexNumber.integerValue : NSNotFound;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id sequence = nil, root = nil;
            NSMutableArray *allClips = nil;
            NSMutableOrderedSet *roleOrder = nil;
            NSString *error = nil;
            if (!SpliceKit_mixerBuildRoleSnapshot(SpliceKit_getActiveTimelineModule(), &sequence, &root,
                                                  &allClips, &roleOrder, &error)) {
                result = @{@"error": error ?: @"Unable to inspect mixer roles"};
                return;
            }
            NSString *scope = SpliceKit_mixerManagedBusScopeKey(sequence, root);
            SpliceKit_mixerAddManagedBusRolesToRoleOrder(roleOrder, scope);
            NSString *role = nil;
            NSInteger index = NSNotFound;
            NSUInteger managedIndex = NSNotFound;
            NSMutableDictionary *entry = nil;
            id effect = nil, stack = nil;
            NSInteger resolvedIndex = NSNotFound;
            if (busEffectID.length > 0) {
                entry = SpliceKit_mixerManagedBusEntryForID(busEffectID, &role, &managedIndex);
                if (!entry) {
                    result = @{@"error": @"Managed bus effect not found", @"busEffectID": busEffectID};
                    return;
                }
            } else if (SpliceKit_mixerResolveEffectHandleParams(params, &effect, &stack, &resolvedIndex, &error)) {
                if (!effect || !stack) {
                    result = @{@"error": error ?: @"Unable to resolve mixer bus effect handle"};
                    return;
                }
            } else {
                role = SpliceKit_mixerRoleFromParams(params, roleOrder, &index);
                if (!role.length) {
                    result = @{@"error": @"role or index parameter required"};
                    return;
                }
                entry = SpliceKit_mixerManagedBusEntryForRoleDisplayIndex(role, effectIndex, &managedIndex);
            }

            NSArray<NSDictionary *> *changes = nil;
            if (entry) {
                if (![entry[@"scopeKey"] isEqualToString:scope]) {
                    result = @{@"error": @"Managed bus effect belongs to a different timeline"};
                    return;
                }
                changes = SpliceKit_mixerManagedEffectChanges(entry, sequence);
            } else if (effect) {
                changes = @[@{@"effect": effect, @"effectStack": stack}];
            } else {
                NSArray *objects = SpliceKit_mixerObjectsForRole(allClips, role);
                NSMutableArray *indexed = [NSMutableArray array];
                for (NSDictionary *target in SpliceKit_mixerBusTargetsForRoleObjects(objects, fallback.boolValue)) {
                    id targetStack = target[@"effectStack"];
                    id targetEffect = SpliceKit_mixerEffectAtIndex(targetStack, effectIndex);
                    if (targetEffect) [indexed addObject:@{@"effect": targetEffect, @"effectStack": targetStack,
                                                          @"object": target[@"object"]}];
                }
                if (indexed.count == 0) {
                    result = @{@"error": @"No bus effect found at that index", @"effectIndex": @(effectIndex)};
                    return;
                }
                changes = indexed;
            }

            error = SpliceKit_mixerMutateBusEffects(changes, enabled);
            if (error) { result = @{@"error": error}; return; }
            if (entry) {
                if (enabled) {
                    entry[@"enabled"] = enabled;
                } else {
                    [SpliceKit_mixerManagedBusEntriesForRole(role, NO) removeObjectIdenticalTo:entry];
                    SpliceKit_mixerPruneManagedBusRole(role);
                }
            }
            SpliceKit_mixerReconcileManagedBusEffects(allClips, sequence, root);
            if (entry && enabled) changes = SpliceKit_mixerManagedEffectChanges(entry, sequence);

            NSMutableArray *summaries = [NSMutableArray arrayWithCapacity:changes.count];
            for (NSDictionary *change in changes) {
                [summaries addObject:SpliceKit_mixerBusTargetSummary(change[@"object"], change[@"effectStack"])];
            }
            NSMutableDictionary *response = [@{@"ok": @YES, @"busObjectCount": @(summaries.count),
                                               @"targets": summaries} mutableCopy];
            if (enabled) response[@"enabled"] = enabled;
            if (entry) {
                response[@"role"] = role;
                response[@"index"] = managedIndex == NSNotFound ? @(-1) : @(managedIndex);
                response[@"busEffectID"] = entry[@"busEffectID"];
            } else if (effect) {
                response[@"effectIndex"] = @(resolvedIndex);
                if (enabled) response[@"effect"] = SpliceKit_mixerEffectSummary(effect, (NSUInteger)resolvedIndex);
            } else {
                response[@"role"] = role;
                response[@"index"] = @(index);
                response[@"effectIndex"] = @(effectIndex);
            }
            result = response;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Final Cut Pro did not change the mixer bus effect"};
}

NSDictionary *SpliceKit_handleMixerSetBusEffectEnabled(NSDictionary *params) {
    NSNumber *enabled = SpliceKit_jsonNumber(params[@"enabled"]);
    if (!enabled) return @{@"error": @"enabled parameter required (Boolean)"};
    return SpliceKit_mixerChangeBusEffect(params, @(enabled.boolValue));
}

NSDictionary *SpliceKit_handleMixerRemoveBusEffect(NSDictionary *params) {
    return SpliceKit_mixerChangeBusEffect(params, nil);
}

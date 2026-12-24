//
//  SpliceKitMixerBusRPCMutation.m
//  Enables, disables, and removes mixer bus effects.
//

#import "SpliceKitMixerBusRPCInternal.h"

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

//
//  SpliceKitMixerRPCRoles.m
//  Handles solo and mute requests for timeline roles.
//

#import "SpliceKitServerInternal.h"

// mixer.setSolo — solo role faders by writing FCP's native sequence solo set
NSDictionary *SpliceKit_handleMixerSetSolo(NSDictionary *params) {
    NSString *mode = [params[@"mode"] isKindOfClass:[NSString class]] ? params[@"mode"] : @"toggle";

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

            SEL setSoloedSel = NSSelectorFromString(@"setSoloedObjects:");
            if (![sequence respondsToSelector:setSoloedSel]) {
                result = @{@"error": @"FCP sequence does not expose solo controls"};
                return;
            }

            if ([mode isEqualToString:@"clear"]) {
                ((void (*)(id, SEL, id))objc_msgSend)(sequence, setSoloedSel, nil);
                result = @{
                    @"ok": @YES,
                    @"mode": mode,
                    @"soloed": @NO,
                    @"soloActive": @NO,
                    @"soloObjectCount": @(0)
                };
                return;
            }

            NSInteger index = NSNotFound;
            NSString *role = SpliceKit_mixerRoleFromParams(params, roleOrder, &index);
            if (role.length == 0) {
                result = @{@"error": @"role or index parameter required"};
                return;
            }

            NSArray *roleObjects = SpliceKit_mixerObjectsForRole(allClips, role);
            if (roleObjects.count == 0) {
                result = @{@"error": @"No timeline objects found for this mixer role"};
                return;
            }

            NSSet *currentSoloed = SpliceKit_mixerSoloedObjects(sequence) ?: [NSSet set];
            NSMutableSet *nextSoloed = [NSMutableSet setWithSet:currentSoloed];
            BOOL currentlySoloed = SpliceKit_mixerSetIntersectsObjects(currentSoloed, roleObjects);

            BOOL hasExplicitSolo = (params[@"solo"] != nil);
            BOOL targetSoloed = hasExplicitSolo ? [params[@"solo"] boolValue] : !currentlySoloed;
            if ([mode isEqualToString:@"add"]) {
                targetSoloed = YES;
            } else if ([mode isEqualToString:@"remove"]) {
                targetSoloed = NO;
            } else if ([mode isEqualToString:@"exclusive"]) {
                if (!hasExplicitSolo) targetSoloed = YES;
                [nextSoloed removeAllObjects];
            } else if (![mode isEqualToString:@"toggle"]) {
                result = @{@"error": @"mode must be toggle, exclusive, add, remove, or clear"};
                return;
            }

            if (targetSoloed) {
                [nextSoloed addObjectsFromArray:roleObjects];
            } else {
                [nextSoloed minusSet:[NSSet setWithArray:roleObjects]];
            }

            NSSet *nextSet = nextSoloed.count > 0 ? [NSSet setWithSet:nextSoloed] : nil;
            ((void (*)(id, SEL, id))objc_msgSend)(sequence, setSoloedSel, nextSet);

            BOOL roleSoloed = SpliceKit_mixerSetIntersectsObjects(nextSet, roleObjects);
            result = @{
                @"ok": @YES,
                @"mode": mode,
                @"role": role,
                @"index": @(index),
                @"soloed": @(roleSoloed),
                @"soloActive": @(nextSet.count > 0),
                @"roleObjectCount": @(roleObjects.count),
                @"soloObjectCount": @(nextSet.count)
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// mixer.setMute — mute role faders through FCP's disabled audio-role playback map
NSDictionary *SpliceKit_handleMixerSetMute(NSDictionary *params) {
    NSString *mode = [params[@"mode"] isKindOfClass:[NSString class]] ? params[@"mode"] : @"toggle";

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

            id playbackRoot = rootObject ? rootObject : sequence;

            if ([mode isEqualToString:@"clear"]) {
                NSMutableOrderedSet *allRoleUIDs = [NSMutableOrderedSet orderedSet];
                for (NSString *role in roleOrder) {
                    [allRoleUIDs addObjectsFromArray:SpliceKit_mixerRoleUIDsForRole(allClips, role)];
                }
                if (allRoleUIDs.count > 0) {
                    NSString *setError = nil;
                    BOOL ok = SpliceKit_mixerSetAudioRolesEnabled(
                        playbackRoot, sequence, [NSSet setWithArray:[allRoleUIDs array]], YES, &setError);
                    if (!ok) {
                        result = @{@"error": setError ?: @"Failed to clear mixer role mutes"};
                        return;
                    }
                }
                result = @{
                    @"ok": @YES,
                    @"mode": mode,
                    @"muted": @NO,
                    @"roleUIDCount": @(allRoleUIDs.count)
                };
                return;
            }

            NSInteger index = NSNotFound;
            NSString *role = SpliceKit_mixerRoleFromParams(params, roleOrder, &index);
            if (role.length == 0) {
                result = @{@"error": @"role or index parameter required"};
                return;
            }

            NSArray<NSString *> *roleUIDs = SpliceKit_mixerRoleUIDsForRole(allClips, role);
            if (roleUIDs.count == 0) {
                result = @{@"error": @"No audio role UIDs found for this mixer fader"};
                return;
            }

            NSSet *disabledAudioRoleUIDs = SpliceKit_mixerDisabledAudioRoleUIDsForRootObject(rootObject, sequence);
            NSUInteger mutedUIDCount = SpliceKit_mixerCountDisabledRoleUIDs(roleUIDs, disabledAudioRoleUIDs);
            BOOL currentlyMuted = (roleUIDs.count > 0 && mutedUIDCount == roleUIDs.count);

            BOOL hasExplicitMuted = (params[@"muted"] != nil);
            BOOL targetMuted = hasExplicitMuted ? [params[@"muted"] boolValue] : !currentlyMuted;
            if ([mode isEqualToString:@"mute"]) {
                targetMuted = YES;
            } else if ([mode isEqualToString:@"unmute"]) {
                targetMuted = NO;
            } else if (![mode isEqualToString:@"toggle"]) {
                result = @{@"error": @"mode must be toggle, mute, unmute, or clear"};
                return;
            }

            NSString *setError = nil;
            BOOL ok = SpliceKit_mixerSetAudioRolesEnabled(
                playbackRoot, sequence, [NSSet setWithArray:roleUIDs], !targetMuted, &setError);
            if (!ok) {
                result = @{@"error": setError ?: @"Failed to update mixer role mute"};
                return;
            }

            result = @{
                @"ok": @YES,
                @"mode": mode,
                @"role": role,
                @"index": @(index),
                @"muted": @(targetMuted),
                @"roleUIDCount": @(roleUIDs.count)
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
	    return result;
}

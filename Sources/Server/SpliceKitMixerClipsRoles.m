//
//  SpliceKitMixerClipsRoles.m
//  Builds role snapshots and manages timeline role state.
//

#import "SpliceKitServerInternal.h"

NSMutableOrderedSet *SpliceKit_mixerRoleOrderFromClips(NSArray<NSDictionary *> *allClips) {
    NSMutableOrderedSet *roleOrder = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *clip in allClips) {
        NSString *r = clip[@"role"];
        if ([r containsString:@"Dialogue"]) [roleOrder addObject:r];
    }
    for (NSDictionary *clip in allClips) {
        NSString *r = clip[@"role"];
        if ([r containsString:@"Music"]) [roleOrder addObject:r];
    }
    for (NSDictionary *clip in allClips) {
        NSString *r = clip[@"role"];
        if ([r containsString:@"Effects"]) [roleOrder addObject:r];
    }
    for (NSDictionary *clip in allClips) {
        NSString *r = clip[@"role"];
        if (r.length > 0) [roleOrder addObject:r];
    }
    return roleOrder;
}

NSArray *SpliceKit_mixerObjectsForRole(NSArray<NSDictionary *> *allClips, NSString *role) {
    if (role.length == 0) return @[];
    NSMutableArray *objects = [NSMutableArray array];
    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    for (NSDictionary *clip in allClips) {
        if (![clip[@"role"] isEqualToString:role]) continue;
        id item = clip[@"item"];
        if (!item) continue;
        NSString *key = SpliceKit_handlePointerKey(item);
        if (key.length > 0 && [visited containsObject:key]) continue;
        if (key.length > 0) [visited addObject:key];
        [objects addObject:item];
    }
    return objects;
}

NSArray<NSString *> *SpliceKit_mixerRoleUIDsForRole(NSArray<NSDictionary *> *allClips, NSString *role) {
    if (role.length == 0) return @[];
    NSMutableOrderedSet<NSString *> *roleUIDs = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *clip in allClips) {
        if (![clip[@"role"] isEqualToString:role]) continue;
        NSString *roleUID = clip[@"roleUID"];
        if (roleUID.length > 0) [roleUIDs addObject:roleUID];
    }
    return [roleUIDs array];
}

BOOL SpliceKit_mixerSetIntersectsObjects(NSSet *set, NSArray *objects) {
    if (set.count == 0 || objects.count == 0) return NO;
    for (id object in objects) {
        if ([set containsObject:object]) return YES;
    }
    return NO;
}

BOOL SpliceKit_mixerBuildRoleSnapshot(id timeline,
                                             id *outSequence,
                                             id *outRootObject,
                                             NSMutableArray **outAllClips,
                                             NSMutableOrderedSet **outRoleOrder,
                                             NSString **outError) {
    if (!timeline) {
        if (outError) *outError = @"No active timeline module. Is a project open?";
        return NO;
    }

    id sequence = nil;
    @try {
        if ([timeline respondsToSelector:@selector(sequence)]) {
            sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
        }
    } @catch (NSException *e) {}
    if (!sequence) {
        if (outError) *outError = @"No sequence in timeline.";
        return NO;
    }

    id primaryObj = nil;
    @try {
        if ([sequence respondsToSelector:@selector(primaryObject)]) {
            primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
        }
    } @catch (NSException *e) {}
    if (!primaryObj) {
        if (outError) *outError = @"No primary object on sequence";
        return NO;
    }

    id spineItems = nil;
    @try {
        if ([primaryObj respondsToSelector:@selector(containedItems)]) {
            spineItems = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));
        }
    } @catch (NSException *e) {}
    if (!spineItems || ![spineItems isKindOfClass:[NSArray class]]) {
        if (outError) *outError = @"No spine items found";
        return NO;
    }

    SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    BOOL canGetRange = [primaryObj respondsToSelector:erSel];
    NSMutableArray *allClips = [NSMutableArray array];
    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    for (id item in (NSArray *)spineItems) {
        SpliceKit_mixerCollectClipEntries(item, primaryObj, erSel, canGetRange,
                                          0, 0.0, 0.0, allClips, visited, nil);
    }

    if (outSequence) *outSequence = sequence;
    if (outRootObject) *outRootObject = primaryObj;
    if (outAllClips) *outAllClips = allClips;
    if (outRoleOrder) *outRoleOrder = SpliceKit_mixerRoleOrderFromClips(allClips);
    return YES;
}

NSString *SpliceKit_mixerRoleFromParams(NSDictionary *params,
                                               NSMutableOrderedSet *roleOrder,
                                               NSInteger *outIndex) {
    NSString *role = [params[@"role"] isKindOfClass:[NSString class]] ? params[@"role"] : nil;
    NSInteger index = NSNotFound;
    if (role.length == 0 && params[@"index"]) {
        index = [params[@"index"] integerValue];
        if (index >= 0 && (NSUInteger)index < roleOrder.count) {
            role = [roleOrder objectAtIndex:(NSUInteger)index];
        }
    } else if (role.length > 0) {
        NSUInteger found = [roleOrder indexOfObject:role];
        if (found != NSNotFound) index = (NSInteger)found;
    }
    if (outIndex) *outIndex = index;
    return role;
}

NSSet *SpliceKit_mixerSoloedObjects(id sequence) {
    @try {
        SEL soloedObjectsSel = NSSelectorFromString(@"soloedObjects");
        if ([sequence respondsToSelector:soloedObjectsSel]) {
            id rawSoloed = ((id (*)(id, SEL))objc_msgSend)(sequence, soloedObjectsSel);
            if ([rawSoloed isKindOfClass:[NSSet class]]) return rawSoloed;
        }
    } @catch (NSException *e) {}
    return nil;
}

static NSSet *SpliceKit_mixerDisabledAudioRoleUIDs(id sequence) {
    @try {
        SEL disabledSel = NSSelectorFromString(@"roleUIDsForDisabledAVRolesOfType:");
        if ([sequence respondsToSelector:disabledSel]) {
            id disabled = ((id (*)(id, SEL, int))objc_msgSend)(sequence, disabledSel, 0);
            if ([disabled isKindOfClass:[NSSet class]]) return disabled;
        }
    } @catch (NSException *e) {}
    return nil;
}

NSSet *SpliceKit_mixerDisabledAudioRoleUIDsForRootObject(id rootObject, id sequence) {
    @try {
        Class playbackRolesClass = objc_getClass("FFTimelinePlaybackRoles");
        SEL disabledMapSel = NSSelectorFromString(@"disabledRoleUIDsMapForRootItem:");
        if (playbackRolesClass && rootObject && [playbackRolesClass respondsToSelector:disabledMapSel]) {
            id map = ((id (*)(Class, SEL, id))objc_msgSend)(playbackRolesClass, disabledMapSel, rootObject);
            if ([map respondsToSelector:@selector(objectForKey:)]) {
                id disabledAudio = ((id (*)(id, SEL, id))objc_msgSend)(map, @selector(objectForKey:), @0);
                if ([disabledAudio isKindOfClass:[NSSet class]]) return disabledAudio;
            }
        }
    } @catch (NSException *e) {}
    return SpliceKit_mixerDisabledAudioRoleUIDs(sequence);
}

NSUInteger SpliceKit_mixerCountDisabledRoleUIDs(NSArray<NSString *> *roleUIDs, NSSet *disabledRoleUIDs) {
    if (roleUIDs.count == 0 || disabledRoleUIDs.count == 0) return 0;
    NSUInteger count = 0;
    for (NSString *roleUID in roleUIDs) {
        if ([disabledRoleUIDs containsObject:roleUID]) count++;
    }
    return count;
}

BOOL SpliceKit_mixerSetAudioRolesEnabled(id rootObject,
                                                id sequence,
                                                NSSet<NSString *> *roleUIDs,
                                                BOOL enabled,
                                                NSString **outError) {
    if (roleUIDs.count == 0) {
        if (outError) *outError = @"No audio role UIDs found for this mixer fader";
        return NO;
    }

    Class playbackRolesClass = objc_getClass("FFTimelinePlaybackRoles");
    SEL setRolesSel = NSSelectorFromString(@"setAudioVideoEnabledState:forAudioRoles:forVideoRoles:inRootItem:");
    if (playbackRolesClass && [playbackRolesClass respondsToSelector:setRolesSel] && rootObject) {
        ((void (*)(Class, SEL, BOOL, id, id, id))objc_msgSend)(
            playbackRolesClass, setRolesSel, enabled, roleUIDs, [NSSet set], rootObject);
        return YES;
    }

    SEL setDisabledSel = NSSelectorFromString(@"setRoleUIDsForDisabledAudio:video:");
    if (![sequence respondsToSelector:setDisabledSel]) {
        if (outError) *outError = @"FCP sequence does not expose disabled audio role controls";
        return NO;
    }

    NSMutableSet *nextDisabled = [NSMutableSet setWithSet:(SpliceKit_mixerDisabledAudioRoleUIDs(sequence) ?: [NSSet set])];
    if (enabled) {
        [nextDisabled minusSet:roleUIDs];
    } else {
        [nextDisabled unionSet:roleUIDs];
    }

    NSSet *disabledVideo = nil;
    @try {
        SEL disabledSel = NSSelectorFromString(@"roleUIDsForDisabledAVRolesOfType:");
        if ([sequence respondsToSelector:disabledSel]) {
            id rawDisabledVideo = ((id (*)(id, SEL, int))objc_msgSend)(sequence, disabledSel, 1);
            if ([rawDisabledVideo isKindOfClass:[NSSet class]]) disabledVideo = rawDisabledVideo;
        }
    } @catch (NSException *e) {}

    ((void (*)(id, SEL, id, id))objc_msgSend)(
        sequence, setDisabledSel, nextDisabled, disabledVideo ?: [NSSet set]);
    return YES;
}

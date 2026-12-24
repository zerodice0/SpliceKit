//
//  SpliceKitTimelineActionsSpecial.m
//  Handles undo, transitions, keyframe removal, and audio mute.
//

#import "SpliceKitTimelineActionsInternal.h"

BOOL SpliceKit_tryTimelineHistoryAction(NSString *action, NSDictionary *__strong *result) {
    // Undo/redo are special — they don't go through the timeline module's responder chain.
    // Instead we need to find the document's undo manager directly. The path is:
    // PEAppController -> _targetLibrary -> libraryDocument -> undoManager
    if ([action isEqualToString:@"undo"] || [action isEqualToString:@"redo"]) {
        __block NSDictionary *undoResult = nil;
        SpliceKit_executeOnMainThread(^{
            @try {
                id app = ((id (*)(id, SEL))objc_msgSend)(
                    objc_getClass("NSApplication"), @selector(sharedApplication));
                id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
                // PEAppController -> _targetLibrary -> libraryDocument -> undoManager
                SEL libSel = NSSelectorFromString(@"_targetLibrary");
                id library = nil;
                if ([delegate respondsToSelector:libSel]) {
                    library = ((id (*)(id, SEL))objc_msgSend)(delegate, libSel);
                }
                if (!library) {
                    // Fallback: get first active library
                    id libs = SpliceKit_activeLibraries();
                    if ([libs respondsToSelector:@selector(firstObject)]) {
                        library = ((id (*)(id, SEL))objc_msgSend)(libs, @selector(firstObject));
                    }
                }
                if (!library) {
                    undoResult = @{@"error": @"No library found for undo"};
                    return;
                }
                id doc = ((id (*)(id, SEL))objc_msgSend)(library, @selector(libraryDocument));
                if (!doc) {
                    undoResult = @{@"error": @"No document found for undo"};
                    return;
                }
                id um = ((id (*)(id, SEL))objc_msgSend)(doc, @selector(undoManager));
                if (!um) {
                    undoResult = @{@"error": @"No undo manager"};
                    return;
                }

                SEL undoSel = [action isEqualToString:@"undo"] ? @selector(undo) : @selector(redo);
                SEL canSel = [action isEqualToString:@"undo"] ? @selector(canUndo) : @selector(canRedo);
                SEL nameSel = [action isEqualToString:@"undo"] ? @selector(undoActionName) : @selector(redoActionName);

                BOOL can = ((BOOL (*)(id, SEL))objc_msgSend)(um, canSel);
                if (!can) {
                    undoResult = @{@"error": [NSString stringWithFormat:@"Cannot %@ - nothing to %@", action, action]};
                    return;
                }

                NSString *actionName = ((id (*)(id, SEL))objc_msgSend)(um, nameSel);
                ((void (*)(id, SEL))objc_msgSend)(um, undoSel);
                undoResult = @{@"action": action, @"status": @"ok",
                              @"actionName": actionName ?: @""};
            } @catch (NSException *e) {
                undoResult = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
            }
        });
        *result = undoResult;
        return YES;
    }
    return NO;
}

BOOL SpliceKit_tryTimelineTransitionAction(NSString *action, NSDictionary *__strong *result) {
    // Add transition to ALL edit points: select all → addTransition
    // FCP natively adds transitions at every edit point when all clips are selected.
    if ([action isEqualToString:@"addTransitionToAll"]) {
        __block NSDictionary *allResult = nil;
        SpliceKit_executeOnMainThread(^{
            @try {
                id timelineModule = SpliceKit_getActiveTimelineModule();
                if (!timelineModule) {
                    allResult = @{@"error": @"No active timeline module"};
                    return;
                }

                NSUInteger before = SpliceKit_transitionCount(timelineModule);

                // Select all clips
                SEL selectAllSel = @selector(selectAll:);
                if ([timelineModule respondsToSelector:selectAllSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, selectAllSel, nil);
                } else {
                    [[NSApplication sharedApplication] sendAction:selectAllSel to:nil from:nil];
                }

                // Add transition — FCP adds to all edit points when all clips selected
                SEL addSel = @selector(addTransition:);
                if ([timelineModule respondsToSelector:addSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, addSel, nil);
                } else {
                    [[NSApplication sharedApplication] sendAction:addSel to:nil from:nil];
                }

                __block NSUInteger after = SpliceKit_transitionCount(timelineModule);
                if (after == before) {
                    // FCP may be asking whether to overlap clips with no media handles.
                    SpliceKit_spinUntil(0.5, ^BOOL{
                        after = SpliceKit_transitionCount(timelineModule);
                        return after > before;
                    });
                }
                NSUInteger added = (after > before) ? (after - before) : 0;

                SpliceKit_log(@"[Transition] Added %lu transitions to all edit points (total: %lu)",
                              (unsigned long)added, (unsigned long)after);

                allResult = @{
                    @"action": @"addTransitionToAll",
                    @"status": @"ok",
                    @"transitionsAdded": @(added),
                    @"totalTransitions": @(after)
                };
            } @catch (NSException *e) {
                allResult = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
            }
        });
        *result = allResult ?: @{@"error": @"Failed to add transitions to all clips"};
        return YES;
    }
    return NO;
}

BOOL SpliceKit_tryTimelineKeyframeAction(NSString *action, NSDictionary *__strong *result) {
    if ([action isEqualToString:@"removeAllKeyframesFromClip"]) {
        __block NSDictionary *clearResult = nil;
        SpliceKit_executeOnMainThread(^{
            @try {
                id timelineModule = SpliceKit_getActiveTimelineModule();
                if (!timelineModule) {
                    clearResult = @{@"error": @"No active timeline module"};
                    return;
                }

                BOOL autoSelected = NO;
                id clip = SpliceKit_getSelectedTimelineItem(timelineModule);
                if (!clip) {
                    SEL selectAtPlayhead = NSSelectorFromString(@"selectClipAtPlayhead:");
                    if ([timelineModule respondsToSelector:selectAtPlayhead]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, selectAtPlayhead, nil);
                    } else {
                        [[NSApplication sharedApplication] sendAction:selectAtPlayhead to:nil from:nil];
                    }
                    autoSelected = YES;
                    clip = SpliceKit_getSelectedTimelineItem(timelineModule);
                }

                if (!clip) {
                    clearResult = @{@"error": @"No clip selected and none found at playhead"};
                    return;
                }

                NSUInteger channelsCleared = 0;
                NSUInteger keyframesRemoved = 0;
                NSMutableArray *targetResults = [NSMutableArray array];
                for (id target in SpliceKit_keyframeTargetsForClip(clip)) {
                    NSDictionary *targetResult = SpliceKit_removeAllKeyframesFromEffectStack(
                        target, @"Remove All Keyframes");
                    if (!targetResult) continue;
                    channelsCleared += [targetResult[@"channelsCleared"] unsignedIntegerValue];
                    keyframesRemoved += [targetResult[@"keyframesRemoved"] unsignedIntegerValue];
                    [targetResults addObject:targetResult];
                }

                NSMutableDictionary *payload = [@{
                    @"action": @"removeAllKeyframesFromClip",
                    @"status": @"ok",
                    @"channelsCleared": @(channelsCleared),
                    @"keyframesRemoved": @(keyframesRemoved),
                    @"autoSelected": @(autoSelected),
                } mutableCopy];

                if (targetResults.count > 0) payload[@"targets"] = targetResults;
                @try {
                    if ([clip respondsToSelector:@selector(displayName)]) {
                        id name = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName));
                        if (name) payload[@"clipName"] = [name description];
                    }
                } @catch (NSException *e) {}
                payload[@"selectedClass"] = NSStringFromClass([clip class]);

                if (channelsCleared == 0) {
                    payload[@"note"] = @"No keyframed channels found on the selected clip";
                }
                SpliceKit_log(@"[Keyframes] removeAllKeyframesFromClip class=%@ channels=%lu keyframes=%lu",
                              NSStringFromClass([clip class]),
                              (unsigned long)channelsCleared,
                              (unsigned long)keyframesRemoved);
                clearResult = payload;
            } @catch (NSException *e) {
                clearResult = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
            }
        });
        *result = clearResult ?: @{@"error": @"Failed to remove keyframes from clip"};
        return YES;
    }
    return NO;
}

BOOL SpliceKit_tryTimelineAudioAction(NSString *action, NSDictionary *__strong *result) {
    // === Toggle Mute Audio ===
    // Mutes or unmutes audio on selected clips (or clip at playhead if nothing selected).
    // Works like "Disable Clip" (V) but for the audio portion only.
    // Uses FFAnchoredTimelineModule's native doMute: which toggles audioPlayEnable.
    if ([action isEqualToString:@"toggleMuteAudio"]) {
        __block NSDictionary *muteResult = nil;
        SpliceKit_executeOnMainThread(^{
            @try {
                id timelineModule = SpliceKit_getActiveTimelineModule();
                if (!timelineModule) {
                    muteResult = @{@"error": @"No active timeline module"};
                    return;
                }

                // Check for selected items
                SEL selectedSel = NSSelectorFromString(@"selectedItems");
                id selectedItems = nil;
                if ([timelineModule respondsToSelector:selectedSel]) {
                    selectedItems = ((id (*)(id, SEL))objc_msgSend)(timelineModule, selectedSel);
                }

                // If nothing selected, select clip at playhead first
                BOOL autoSelected = NO;
                if (!selectedItems || [selectedItems count] == 0) {
                    SEL selectAtPlayhead = NSSelectorFromString(@"selectClipAtPlayhead:");
                    if ([timelineModule respondsToSelector:selectAtPlayhead]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, selectAtPlayhead, nil);
                        autoSelected = YES;
                    } else {
                        [[NSApplication sharedApplication] sendAction:selectAtPlayhead to:nil from:nil];
                        autoSelected = YES;
                    }
                    // Re-read selection
                    if ([timelineModule respondsToSelector:selectedSel]) {
                        selectedItems = ((id (*)(id, SEL))objc_msgSend)(timelineModule, selectedSel);
                    }
                }

                if (!selectedItems || [selectedItems count] == 0) {
                    muteResult = @{@"error": @"No clip selected and none found at playhead"};
                    return;
                }

                // Use FCP's built-in adjustVolumeByAmount:isRelative:actionName: on the
                // timeline module. Mute sets -96 dB (silence), unmute restores to 0 dB.
                // This handles all clip types, undo, and connected storylines natively.
                //
                // Detect muted state by reading the audio volume channel from the
                // selected clip's effect stack.
                SEL adjustVolSel = NSSelectorFromString(@"adjustVolumeByAmount:isRelative:actionName:");
                if (![timelineModule respondsToSelector:adjustVolSel]) {
                    muteResult = @{@"error": @"Timeline module does not support volume adjustment"};
                    return;
                }

                // Detect muted state via newVolume.amount on the first selected clip.
                // FFAnchoredObject.newVolume returns an IXVolume; its amount is e.g. "0dB" or "-96dB".
                BOOL isMuted = NO;
                SEL newVolSel = NSSelectorFromString(@"newVolume");
                for (id item in selectedItems) {
                    if (![item respondsToSelector:newVolSel]) continue;
                    id vol = ((id (*)(id, SEL))objc_msgSend)(item, newVolSel);
                    if (!vol) continue;
                    id amountStr = ((id (*)(id, SEL))objc_msgSend)(vol, @selector(amount));
                    if (amountStr && [amountStr isKindOfClass:[NSString class]]) {
                        if ([amountStr hasPrefix:@"-96"]) isMuted = YES;
                    }
                    break;
                }

                BOOL shouldMute = !isMuted;
                NSString *actionName = shouldMute ? @"Mute Audio" : @"Unmute Audio";

                if (shouldMute) {
                    // Mute: set volume to -96 dB (silence)
                    ((void (*)(id, SEL, double, BOOL, id))objc_msgSend)(
                        timelineModule, adjustVolSel, -96.0, NO, actionName);
                } else {
                    // Unmute: undo the mute (restore previous volume via undo manager)
                    id um = SpliceKit_getUndoManager();
                    if (um && ((BOOL (*)(id, SEL))objc_msgSend)(um, @selector(canUndo))) {
                        NSString *undoName = ((id (*)(id, SEL))objc_msgSend)(um, @selector(undoActionName));
                        if ([undoName containsString:@"Mute"] || [undoName containsString:@"Volume"]) {
                            ((void (*)(id, SEL))objc_msgSend)(um, @selector(undo));
                        } else {
                            // No mute action to undo — set to 0 dB as fallback
                            ((void (*)(id, SEL, double, BOOL, id))objc_msgSend)(
                                timelineModule, adjustVolSel, 0.0, NO, actionName);
                        }
                    } else {
                        // No undo available — set to 0 dB as fallback
                        ((void (*)(id, SEL, double, BOOL, id))objc_msgSend)(
                            timelineModule, adjustVolSel, 0.0, NO, actionName);
                    }
                }

                NSUInteger count = [selectedItems count];
                SpliceKit_log(@"[Audio] %@ audio on %lu clip(s)%s",
                              actionName,
                              (unsigned long)count,
                              autoSelected ? " (auto-selected at playhead)" : "");
                muteResult = @{
                    @"action": @"toggleMuteAudio",
                    @"status": @"ok",
                    @"audioMuted": @(shouldMute),
                    @"clipCount": @(count),
                    @"autoSelected": @(autoSelected)
                };
            } @catch (NSException *e) {
                muteResult = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
            }
        });
        *result = muteResult ?: @{@"error": @"Failed to toggle audio mute"};
        return YES;
    }
    return NO;
}

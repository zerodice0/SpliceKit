//
//  SpliceKitDirectActions.m
//  timeline.directAction: Flexo action* methods called with explicit arguments.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Direct Flexo Action Methods (Parameterized)
//
// The actionMap above handles simple IBAction-style methods (void return, sender arg).
// But many of Flexo's editing methods take real parameters — rates, time values,
// error pointers, item arrays. This handler provides access to those richer APIs.
//
// Clients can either use friendly names ("retimeSetRate" with rate/ripple params)
// or pass raw selectors for full control. The friendly names are preferred because
// they handle parameter marshaling and validation.
//

// Renames a marker through its sequence, which owns the undoable action.
// Returns nil on success, otherwise the reason it failed.
NSString *SpliceKit_renameMarker(id sequence, id marker, NSString *name) {
    SEL isMarkerSel = NSSelectorFromString(@"isTimeMarker");
    if (![marker respondsToSelector:isMarkerSel] ||
        !((BOOL (*)(id, SEL))objc_msgSend)(marker, isMarkerSel)) {
        return @"Object is not a marker";
    }
    SEL renameSel = NSSelectorFromString(@"actionChangeMarkerDisplayName:marker:error:");
    if (![sequence respondsToSelector:renameSel]) {
        return @"Sequence does not support actionChangeMarkerDisplayName:";
    }
    NSError *error = nil;
    BOOL ok = ((BOOL (*)(id, SEL, id, id, NSError **))objc_msgSend)(
        sequence, renameSel, name, marker, &error);
    return ok ? nil : (error.localizedDescription ?: @"Failed to rename marker");
}

NSDictionary *SpliceKit_handleDirectTimelineAction(NSDictionary *params) {
    NSString *action = params[@"action"];
    NSString *rawSelector = params[@"selector"];

    if (!action && !rawSelector) {
        return @{@"error": @"action or selector parameter required"};
    }

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module. Is a project open?"};
                return;
            }

            // Get the root item (primaryObject of the sequence) - needed by most action methods
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline,
                NSSelectorFromString(@"sequence"));
            id rootItem = nil;
            if (sequence) {
                rootItem = ((id (*)(id, SEL))objc_msgSend)(sequence,
                    NSSelectorFromString(@"primaryObject"));
            }

            // Helper: get selected items
            id (^getSelectedItems)(void) = ^{
                SEL selSel = NSSelectorFromString(@"selectedItems");
                if ([timeline respondsToSelector:selSel]) {
                    return ((id (*)(id, SEL))objc_msgSend)(timeline, selSel);
                }
                return (id)nil;
            };

            // === Marker Operations ===
            // Markers are owned by the sequence, not the timeline module. The action
            // methods live on FFAnchoredSequence and take the marker object directly.

            if ([action isEqualToString:@"changeMarkerType"]) {
                // Change marker type: "chapter", "todo", "note"
                NSString *type = params[@"type"] ?: @"note";
                SEL sel;
                if ([type isEqualToString:@"chapter"]) {
                    sel = NSSelectorFromString(@"actionChangeMarkerTypeToChapter:error:");
                } else if ([type isEqualToString:@"todo"]) {
                    sel = NSSelectorFromString(@"actionChangeMarkerTypeToTodo:error:");
                } else {
                    sel = NSSelectorFromString(@"actionChangeMarkerTypeToNote:error:");
                }
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"type": type, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"changeMarkerName"]) {
                // Without a handle, rename the marker FCP's own Edit Marker command
                // would open: the active marker, or the one under the playhead.
                NSString *name = params[@"name"];
                NSString *markerHandle = params[@"marker"];
                if (!name) { result = @{@"error": @"name parameter required"}; return; }
                id marker = nil;
                if (markerHandle) {
                    marker = SpliceKit_resolveHandle(markerHandle);
                    if (!marker) { result = @{@"error": @"Marker handle not found"}; return; }
                } else {
                    SEL markerSel = NSSelectorFromString(@"_preferredMarkerForPlayhead");
                    if ([timeline respondsToSelector:markerSel]) {
                        marker = ((id (*)(id, SEL))objc_msgSend)(timeline, markerSel);
                    }
                }
                if (!marker) { result = @{@"error": @"No marker at the playhead. Move the playhead to a marker or pass marker handle."}; return; }
                NSString *renameError = SpliceKit_renameMarker(sequence, marker, name);
                result = renameError ? @{@"error": renameError}
                                     : @{@"action": action, @"name": name, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"markMarkerCompleted"]) {
                // Mark a todo marker as completed
                id marker = params[@"marker"] ? SpliceKit_resolveHandle(params[@"marker"]) : nil;
                if (!marker) {
                    id selected = getSelectedItems();
                    if ([selected respondsToSelector:@selector(firstObject)]) {
                        marker = ((id (*)(id, SEL))objc_msgSend)(selected, @selector(firstObject));
                    }
                }
                if (!marker) { result = @{@"error": @"No marker found"}; return; }
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionMarkMarkerAsCompleted:marker:error:");
                BOOL completed = [params[@"completed"] boolValue];
                ((void (*)(id, SEL, BOOL, id, NSError **))objc_msgSend)(timeline, sel, completed, marker, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"removeMarker"]) {
                id marker = params[@"marker"] ? SpliceKit_resolveHandle(params[@"marker"]) : nil;
                if (!marker) { result = @{@"error": @"marker handle required"}; return; }
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRemoveMarker:error:");
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, marker, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Retiming / Speed (Direct API) ===
            // These call Flexo's parameterized retime methods directly, bypassing the
            // simple IBAction wrappers. They give precise control over rate, ripple
            // behavior, and variable speed settings. Each one operates on selected items.

            if ([action isEqualToString:@"retimeSetRate"]) {
                // Set exact retime rate with ripple control
                double rate = [params[@"rate"] doubleValue];
                BOOL ripple = [params[@"ripple"] boolValue];
                BOOL allowVariable = params[@"allowVariableSpeed"] ? [params[@"allowVariableSpeed"] boolValue] : YES;
                if (rate <= 0) { result = @{@"error": @"rate must be > 0 (e.g. 0.5 for half speed, 2.0 for double)"}; return; }
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRetimeSetRatePreset:rate:ripple:allowVariableSpeedRetiming:objectsAndNewRanges:error:");
                ((void (*)(id, SEL, id, double, BOOL, BOOL, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, rate, ripple, allowVariable, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"rate": @(rate), @"ripple": @(ripple), @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"retimeHoldPreset"]) {
                // Insert a hold/freeze frame at a specific time
                // This is the direct API for freeze-extend
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRetimeHoldPreset:holdComponentTime:duration:newHoldComponentTime:error:");
                // holdComponentTime and duration come from the selected clip context
                ((void (*)(id, SEL, id, id, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, nil, nil, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"retimeReverse"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRetimeReverseClipPreset:error:");
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"retimeBladeSpeedPreset"]) {
                // Blade at a speed segment boundary
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRetimeBladeSpeedPreset:componentTime:newComponentTime:error:");
                ((void (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, nil, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"retimeSpeedRamp"]) {
                BOOL toZero = [params[@"toZero"] boolValue];
                BOOL fromZero = [params[@"fromZero"] boolValue];
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRetimeSpeedRampPreset:startComponentTime:endComponentTime:toZero:fromZero:error:");
                ((void (*)(id, SEL, id, id, id, BOOL, BOOL, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, nil, nil, toZero, fromZero, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"toZero": @(toZero), @"fromZero": @(fromZero), @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"retimeInstantReplay"]) {
                double rate = params[@"rate"] ? [params[@"rate"] doubleValue] : 0.5;
                BOOL allowVariable = params[@"allowVariableSpeed"] ? [params[@"allowVariableSpeed"] boolValue] : YES;
                BOOL addTitle = params[@"addTitle"] ? [params[@"addTitle"] boolValue] : YES;
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRetimeInstantReplayPreset:range:rate:allowVariableSpeedRetiming:addTitle:objectsAndNewRanges:error:");
                ((void (*)(id, SEL, id, id, double, BOOL, BOOL, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, nil, rate, allowVariable, addTitle, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"rate": @(rate), @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"retimeJumpCut"]) {
                int framesToJump = params[@"framesToJump"] ? [params[@"framesToJump"] intValue] : 5;
                BOOL allowVariable = params[@"allowVariableSpeed"] ? [params[@"allowVariableSpeed"] boolValue] : YES;
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRetimeJumpCutPreset:framesToJump:allowVariableSpeedRetiming:error:");
                ((void (*)(id, SEL, id, int, BOOL, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, framesToJump, allowVariable, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"framesToJump": @(framesToJump), @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"retimeRewind"]) {
                double rewindSpeed = params[@"speed"] ? [params[@"speed"] doubleValue] : 2.0;
                BOOL allowVariable = params[@"allowVariableSpeed"] ? [params[@"allowVariableSpeed"] boolValue] : YES;
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRetimeRewindPreset:rewindSpeed:allowVariableSpeedRetiming:objectsAndNewRanges:error:");
                ((void (*)(id, SEL, id, double, BOOL, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, rewindSpeed, allowVariable, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"speed": @(rewindSpeed), @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"retimeSetInterpolation"]) {
                // Set interpolation type on retime segments
                id selectedItems = getSelectedItems();
                NSString *interpolation = params[@"interpolation"];
                SEL sel = NSSelectorFromString(@"actionRetimeSetInterpolation:edits:");
                ((void (*)(id, SEL, id, id))objc_msgSend)(timeline, sel, interpolation, selectedItems);
                result = @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Trim / Edit (Direct API) ===
            // More precise than the IBAction trim commands, which are mode-dependent
            // and coarse. These take explicit parameters and return errors properly.

            if ([action isEqualToString:@"splitAtTime"]) {
                // Blade/split at exact time on a specific clip or all clips
                // This is more precise than the responder-chain blade
                double time = [params[@"time"] doubleValue];
                int64_t timeValue = (int64_t)(time * 600);
                SEL makeSel = NSSelectorFromString(@"CMTimeMake::");
                id cmtime = nil; // We'll use the Flexo time APIs
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionSplitItems:atTime:forContainer:error:");
                ((void (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, nil, rootItem, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"trimDuration"]) {
                // Trim selected edits to a specific duration
                BOOL isDelta = params[@"isDelta"] ? [params[@"isDelta"] boolValue] : NO;
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionTrimDuration:forEdits:isDelta:error:");
                ((void (*)(id, SEL, id, id, BOOL, NSError **))objc_msgSend)(
                    timeline, sel, nil, selectedItems, isDelta, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"extendOverNextClip"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionExtendOverNextClip:error:");
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"joinThroughEdits"]) {
                BOOL onEdges = params[@"onEdges"] ? [params[@"onEdges"] boolValue] : YES;
                BOOL onLeft = params[@"onLeft"] ? [params[@"onLeft"] boolValue] : YES;
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionJoinThroughEdits:onEdges:onLeft:error:");
                ((void (*)(id, SEL, id, BOOL, BOOL, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, onEdges, onLeft, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"removeEdits"]) {
                BOOL replaceWithGap = params[@"replaceWithGap"] ? [params[@"replaceWithGap"] boolValue] : NO;
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRemoveEdits:replaceWithGap:removeOperation:rootItem:error:");
                ((void (*)(id, SEL, id, BOOL, int, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, replaceWithGap, 0, rootItem, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"replaceWithGap": @(replaceWithGap), @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"insertGapDirect"]) {
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionInsertGap:rootItem:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(timeline, sel, nil, rootItem, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"insertFreezeFrame"]) {
                // Programmatic freeze frame insertion at playhead
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionInsertFreezeFrameAtTime:rootItem:toItems:endTime:error:");
                ((void (*)(id, SEL, id, id, id, id, NSError **))objc_msgSend)(
                    timeline, sel, nil, rootItem, selectedItems, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Nudge (Direct API with amounts) ===

            if ([action isEqualToString:@"nudgeAnchoredItems"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionNudgeAnchoredItems:rootItem:nudgeAmount:error:");
                ((void (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, rootItem, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"nudgeSpineItems"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionNudgeSpineItems:rootItem:nudgeAmount:error:");
                ((void (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, rootItem, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Audio Operations ===
            // Direct audio manipulation — volume (absolute or relative dB), fades,
            // background music flag, audio detach, and A/V sync alignment.

            if ([action isEqualToString:@"changeAudioVolume"]) {
                double amount = [params[@"amount"] doubleValue];
                BOOL isRelative = params[@"relative"] ? [params[@"relative"] boolValue] : YES;
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionChangeAudioVolume:byAmount:overRange:isRelative:error:");
                ((void (*)(id, SEL, id, double, id, BOOL, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, amount, nil, isRelative, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"amount": @(amount), @"relative": @(isRelative), @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"applyAudioFadesDirect"]) {
                BOOL fadeIn = params[@"fadeIn"] ? [params[@"fadeIn"] boolValue] : YES;
                double duration = params[@"duration"] ? [params[@"duration"] doubleValue] : 0.5;
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionApplyAudioFades:objects:fadeInNotOut:fadeDuration:error:");
                ((void (*)(id, SEL, id, id, BOOL, double, NSError **))objc_msgSend)(
                    timeline, sel, nil, selectedItems, fadeIn, duration, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"fadeIn": @(fadeIn), @"duration": @(duration), @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"setAudioPlayEnable"]) {
                BOOL enabled = params[@"enabled"] ? [params[@"enabled"] boolValue] : YES;
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionSetAudioPlayEnable:error:");
                ((void (*)(id, SEL, BOOL, NSError **))objc_msgSend)(timeline, sel, enabled, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"enabled": @(enabled), @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"setBackgroundMusic"]) {
                BOOL isBackground = params[@"enabled"] ? [params[@"enabled"] boolValue] : YES;
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionSetBackgroundMusic:isBackgroundMusic:error:");
                ((void (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, isBackground, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"enabled": @(isBackground), @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"detachAudioDirect"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionDetachAudio:newDetachedEdits:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"alignAudioToVideoDirect"]) {
                id selectedItems = getSelectedItems();
                SEL sel = NSSelectorFromString(@"actionAlignAudioToVideo:endEdits:container:");
                ((void (*)(id, SEL, id, id, id))objc_msgSend)(
                    timeline, sel, selectedItems, nil, rootItem);
                result = @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Multicam / Angles ===
            // FCP's multicam clips have "angles" that can be renamed, deleted,
            // or audio-synced independently.

            if ([action isEqualToString:@"deleteMultiAngle"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionDeleteMultiAngle:error:");
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"renameAngle"]) {
                NSString *newName = params[@"name"];
                if (!newName) { result = @{@"error": @"name parameter required"}; return; }
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRenameAngle:newName:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, newName, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"name": newName, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"audioSyncMultiAngle"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionAudioSyncMultiAngleItems:rootItem:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, rootItem, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Keywords / Roles ===
            // Keywords are FCP's tagging system. Roles control audio/video routing
            // for export (Dialogue, Music, Effects, Titles, etc).

            if ([action isEqualToString:@"addKeywords"]) {
                NSArray *keywords = params[@"keywords"];
                if (!keywords) { result = @{@"error": @"keywords array required"}; return; }
                NSSet *keywordSet = [NSSet setWithArray:keywords];
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionAddKeywordsWithNames:forRange:animationHint:error:");
                ((void (*)(id, SEL, id, id, int, NSError **))objc_msgSend)(
                    timeline, sel, keywordSet, nil, 0, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"keywords": keywords, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"removeKeywords"]) {
                NSArray *keywords = params[@"keywords"];
                if (!keywords) { result = @{@"error": @"keywords array required"}; return; }
                NSSet *keywordSet = [NSSet setWithArray:keywords];
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRemoveKeywordsWithNames:error:");
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, keywordSet, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"setRole"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionSetRole:error:");
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Effects / Masks ===
            // Manipulate effects on selected clips: remove by ID, invert masks,
            // toggle enabled state.

            if ([action isEqualToString:@"removeEffectByID"]) {
                NSString *effectID = params[@"effectID"];
                if (!effectID) { result = @{@"error": @"effectID parameter required"}; return; }
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRemoveEffectID:fromAnchoredObjects:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, effectID, selectedItems, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"effectID": effectID, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"invertEffectMasks"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionInvertEffectMasks:actionName:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, @"Invert Mask", &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"toggleEnabled"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionToggleEnabled:error:");
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Clip Operations ===
            // Structural operations on clips: break apart compound clips, create new
            // compound clips, lift from storyline, rename, delete, move to trash.

            if ([action isEqualToString:@"breakApartClipItems"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionBreakApartClipItems:error:");
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"createCompoundClipDirect"]) {
                BOOL multiClip = [params[@"multicam"] boolValue];
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionCreateCompoundClip:multiClip:spine:error:");
                ((void (*)(id, SEL, id, BOOL, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, multiClip, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"multicam": @(multiClip), @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"liftAnchoredEdits"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionLiftAnchoredEdits:rootItem:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, rootItem, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"renameDirect"]) {
                NSString *newName = params[@"name"];
                if (!newName) { result = @{@"error": @"name parameter required"}; return; }
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRename:actionName:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, newName, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"name": newName, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"deleteItemsInArray"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionDeleteItemsInArray:error:");
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"moveClipsToTrash"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionMoveClipsToTrash:mediaRefsToDelete:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Captions ===
            // Duplicate captions to a different language/format for localization.

            if ([action isEqualToString:@"duplicateCaptions"]) {
                NSString *language = params[@"language"] ?: @"en";
                NSString *format = params[@"format"] ?: @"ITT";
                id selectedItems = getSelectedItems();
                SEL sel = NSSelectorFromString(@"actionDuplicateCaptions:toLanguageIdentifier:andCaptionFormat:");
                ((void (*)(id, SEL, id, id, id))objc_msgSend)(
                    timeline, sel, selectedItems, language, format);
                result = @{@"action": action, @"language": language, @"format": format, @"status": @"ok"};
                return;
            }

            // === Audition / Variants ===
            // Auditions let you stack multiple takes in one timeline slot and cycle
            // through them. "Variants" are the individual takes within an audition.

            if ([action isEqualToString:@"addVariants"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionAddVariants:error:");
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"removeVariants"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionRemoveVariants:error:");
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, selectedItems, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"finalizeVariant"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionFinalizePickFromVariant:rootItem:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, rootItem, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Project / Library ===

            if ([action isEqualToString:@"newProject"]) {
                NSString *name = params[@"name"] ?: @"Untitled";
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionNewProject:name:sequence:actionName:error:");
                ((void (*)(id, SEL, id, id, id, id, NSError **))objc_msgSend)(
                    timeline, sel, nil, name, nil, @"New Project", &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"name": name, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"newEvent"]) {
                NSString *name = params[@"name"] ?: @"New Event";
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionNewEvent:name:actionName:error:");
                ((void (*)(id, SEL, id, id, id, NSError **))objc_msgSend)(
                    timeline, sel, nil, name, @"New Event", &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"name": name, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"validateAndRepair"]) {
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionValidateAndRepair:validateMode:error:");
                ((void (*)(id, SEL, id, int, NSError **))objc_msgSend)(
                    timeline, sel, nil, 0, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Auto-reframe (Direct) ===

            if ([action isEqualToString:@"autoReframeDirect"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionAutoReframe:forContainer:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, rootItem, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Music alignment ===

            if ([action isEqualToString:@"alignToMusicMarkers"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionAlignToMusicMarkers:rootItem:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, rootItem, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"alignClipsAtMusicMarkers"]) {
                BOOL asSplit = [params[@"asSplit"] boolValue];
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionAlignClipsAtMusicMarkersOnItems:rootItem:asSplit:error:");
                ((void (*)(id, SEL, id, id, BOOL, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, rootItem, asSplit, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"asSplit": @(asSplit), @"status": @"ok"};
                return;
            }

            // === Transition operations (Direct) ===

            if ([action isEqualToString:@"addTransitionsDirect"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionAddTransitionsToSpineObjects:before:after:effects:transitionOverlapType:transitionsCreated:rootItem:reportErrors:error:");
                ((void (*)(id, SEL, id, id, id, id, int, id, id, BOOL, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, nil, nil, nil, 0, nil, rootItem, YES, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Analyze and optimize ===

            if ([action isEqualToString:@"analyzeAndOptimize"]) {
                id selectedItems = getSelectedItems();
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionPerformAnalyzeAndOptimizeClips:options:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, selectedItems, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Lane conflict resolution ===

            if ([action isEqualToString:@"resolveLaneConflicts"]) {
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionResolveLaneConflictsInContainer:excludedItems:error:");
                ((void (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                    timeline, sel, rootItem, nil, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            if ([action isEqualToString:@"resolveLaneGaps"]) {
                NSError *error = nil;
                SEL sel = NSSelectorFromString(@"actionResolveLaneGapsInContainer:error:");
                ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, rootItem, &error);
                result = error ? @{@"error": error.localizedDescription}
                               : @{@"action": action, @"status": @"ok"};
                return;
            }

            // === Fallback: raw selector invocation ===
            // If a selector string is provided directly, try to call it on the timeline module
            if (rawSelector) {
                SEL sel = NSSelectorFromString(rawSelector);
                if (![timeline respondsToSelector:sel]) {
                    result = @{@"error": [NSString stringWithFormat:@"Timeline module does not respond to %@", rawSelector]};
                    return;
                }
                // Count colons to determine argument count
                NSUInteger colonCount = [[rawSelector componentsSeparatedByString:@":"] count] - 1;
                if (colonCount == 0) {
                    ((void (*)(id, SEL))objc_msgSend)(timeline, sel);
                } else if (colonCount == 1) {
                    ((void (*)(id, SEL, id))objc_msgSend)(timeline, sel, nil);
                } else if (colonCount == 2) {
                    NSError *error = nil;
                    ((void (*)(id, SEL, id, NSError **))objc_msgSend)(timeline, sel, nil, &error);
                    if (error) { result = @{@"error": error.localizedDescription}; return; }
                } else {
                    // For 3+ args, pass nils - caller should use call_method for full control
                    ((void (*)(id, SEL, id, id, id))objc_msgSend)(timeline, sel, nil, nil, nil);
                }
                result = @{@"selector": rawSelector, @"status": @"ok"};
                return;
            }

            result = @{@"error": [NSString stringWithFormat:@"Unknown direct action: %@", action]};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}

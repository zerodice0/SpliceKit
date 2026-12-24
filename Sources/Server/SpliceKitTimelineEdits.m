//
//  SpliceKitTimelineEdits.m
//  Edits on many items at once: markers, blades, batch actions and clip edits.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Range Selection & Batch Export

// Helper: build a CMTime from seconds using the sequence timescale
SpliceKit_CMTime SpliceKit_buildCMTime(double seconds, id timeline) {
    int32_t timescale = 24000; // default
    SEL seqSel = @selector(sequence);
    if ([timeline respondsToSelector:seqSel]) {
        id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel);
        if (sequence) {
            SEL fdSel = NSSelectorFromString(@"frameDuration");
            if ([sequence respondsToSelector:fdSel]) {
                SpliceKit_CMTime fd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, fdSel);
                if (fd.timescale > 0) timescale = fd.timescale;
            }
        }
    }
    double ticks = seconds * timescale;
    if (!(ticks >= -0x1p63 && ticks < 0x1p63)) return (SpliceKit_CMTime){0};
    return (SpliceKit_CMTime){(int64_t)ticks, timescale, kCMTimeFlags_Valid, 0};
}

// Helper: simulate a key press in FCP (posts key down + key up events)
static void SpliceKit_simulateKeyPress(unsigned short keyCode, NSString *chars, NSEventModifierFlags mods) {
    id app = ((id (*)(id, SEL))objc_msgSend)(
        objc_getClass("NSApplication"), @selector(sharedApplication));
    id window = ((id (*)(id, SEL))objc_msgSend)(app, @selector(mainWindow));
    NSInteger winNum = window ? [(NSWindow *)window windowNumber] : 0;

    NSEvent *keyDown = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                        location:NSZeroPoint
                                   modifierFlags:mods
                                       timestamp:[[NSProcessInfo processInfo] systemUptime]
                                    windowNumber:winNum
                                         context:nil
                                      characters:chars
                     charactersIgnoringModifiers:chars
                                       isARepeat:NO
                                         keyCode:keyCode];
    [app sendEvent:keyDown];

    NSEvent *keyUp = [NSEvent keyEventWithType:NSEventTypeKeyUp
                                      location:NSZeroPoint
                                 modifierFlags:mods
                                     timestamp:[[NSProcessInfo processInfo] systemUptime]
                                  windowNumber:winNum
                                       context:nil
                                    characters:chars
                   charactersIgnoringModifiers:chars
                                     isARepeat:NO
                                       keyCode:keyCode];
    [app sendEvent:keyUp];
}

// Helper: seek playhead and mark in/out via direct responder chain (no key simulation)
BOOL SpliceKit_seekAndMark(id timeline, SpliceKit_CMTime time, NSString *actionSelector) {
    CMTime target = {time.value, time.timescale, time.flags, time.epoch};
    if (!SpliceKit_setEditPlayhead(timeline, target) ||
        !SpliceKit_waitForEditPlayhead(timeline, target, 0.05)) return NO;

    // Preserve FCP's I/O selection rules and responder routing. The collected
    // range is in timeline time; selectedRangesOfMedia entries may be local.
    SEL rangeSel = @selector(_collectSelectionRangeForPlayback);
    BOOL canReadRange = [timeline respondsToSelector:rangeSel];
    CMTimeRange before = canReadRange
        ? ((CMTimeRange (*)(id, SEL))STRET_MSG)(timeline, rangeSel) : kCMTimeRangeInvalid;
    BOOL markingIn = [actionSelector isEqualToString:@"setRangeStart:"];
    if (![NSApp sendAction:NSSelectorFromString(actionSelector) to:nil from:nil]) {
        SEL native = markingIn ? @selector(setSelectionStart:) : @selector(setSelectionEnd:);
        if (![timeline respondsToSelector:native]) return NO;
        ((void (*)(id, SEL, id))objc_msgSend)(timeline, native, nil);
    }

    if (canReadRange) {
        SpliceKit_spinUntil(0.05, ^BOOL{
            CMTimeRange after = ((CMTimeRange (*)(id, SEL))STRET_MSG)(timeline, rangeSel);
            if (!CMTIMERANGE_IS_VALID(after)) return NO;
            CMTime edge = markingIn ? after.start : CMTimeRangeGetEnd(after);
            return CMTimeCompare(edge, target) == 0 || !CMTimeRangeEqual(before, after);
        });
    } else {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    return YES;
}

@protocol SpliceKit_TimeMarkerConstruction
- (instancetype)initWithDisplayName:(NSString *)name;
@end

NSSet *SpliceKit_itemsAtTime(id root, CMTime time, int iterationFlags) {
    SEL selector = @selector(itemsAtTime:iterationFlags:);
    if (![root respondsToSelector:selector] || !CMTIME_IS_NUMERIC(time)) return nil;
    id items = ((id (*)(id, SEL, CMTime, int))objc_msgSend)(root, selector, time, iterationFlags);
    return [items isKindOfClass:[NSSet class]] ? items : nil;
}

CMTime SpliceKit_markerTimelineStart(id root) {
    SEL selector = @selector(clippedRange);
    if (![root respondsToSelector:selector]) return kCMTimeInvalid;
    return ((CMTimeRange (*)(id, SEL))STRET_MSG)(root, selector).start;
}

CMTimeRange SpliceKit_projectMarkerRange(id root, CMTime time, CMTime frame, id __strong *clip) {
    SEL floorSel = @selector(floorTime:temporalResolutionMode:error:);
    SEL localSel = @selector(containerToLocalTime:container:);
    id lock = SpliceKit_editModelLock(root);
    if (![lock respondsToSelector:@selector(_readLock)] ||
        ![lock respondsToSelector:@selector(_readUnlock)] ||
        ![root respondsToSelector:floorSel] || !CMTIME_IS_NUMERIC(time)) return kCMTimeRangeInvalid;
    ((void (*)(id, SEL))objc_msgSend)(lock, @selector(_readLock));
    @try {
        // Flags 0 restrict lookup to the primary storyline.
        NSSet *items = SpliceKit_itemsAtTime(root, time, 0);
        id target = items.count == 1 ? items.anyObject : nil;
        if (![target respondsToSelector:localSel] || ![target respondsToSelector:@selector(hasVideo)])
            return kCMTimeRangeInvalid;

        // Flexo floors in timeline coordinates first, then converts the point
        // into the anchored object's coordinates before adding the marker.
        BOOL video = ((BOOL (*)(id, SEL))objc_msgSend)(target, @selector(hasVideo));
        if (!((BOOL (*)(id, SEL, CMTime *, int, NSError **))objc_msgSend)(
                root, floorSel, &time, video ? 0 : 1, NULL) || !CMTIME_IS_NUMERIC(time)) return kCMTimeRangeInvalid;
        CMTime local = ((CMTime (*)(id, SEL, CMTime, id))STRET_MSG)(target, localSel, time, root);
        CMTime duration = video ? frame : SpliceKit_readEditTime(root, @selector(audioSampleDuration));
        if (!CMTIME_IS_NUMERIC(local) || !CMTIME_IS_NUMERIC(duration) || duration.value <= 0)
            return kCMTimeRangeInvalid;

        *clip = target;
        return CMTimeRangeMake(local, duration);
    } @finally {
        ((void (*)(id, SEL))objc_msgSend)(lock, @selector(_readUnlock));
    }
}

// Batch add markers at specific times using direct ObjC calls (no playhead movement needed)
NSDictionary *SpliceKit_handleBatchAddMarkers(NSDictionary *params) {
    NSArray *markers = params[@"markers"];
    if (![markers isKindOfClass:[NSArray class]]) {
        return @{@"error": @"markers array required (each: {time, name, kind})"};
    }
    if (markers.count == 0) {
        return @{@"status": @"ok", @"count": @0, @"applied": @0, @"markers": @[], @"undoSteps": @0};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) { result = @{@"error": @"No sequence in timeline"}; return; }

            CMTime frameDur = SpliceKit_readEditTime(sequence, @selector(frameDuration));
            if (!CMTIME_IS_NUMERIC(frameDur) || frameDur.value <= 0) frameDur = CMTimeMake(1, 24);
            id root = [timeline respondsToSelector:@selector(rootItem)]
                ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) : nil;
            if (!root) { result = @{@"error": @"Cannot access primary storyline"}; return; }
            CMTime timelineStart = SpliceKit_markerTimelineStart(root);

            SEL addSel = @selector(actionAddMarkerToAnchoredObject:isToDo:isChapter:withRange:error:);
            if (![sequence respondsToSelector:addSel]) {
                result = @{@"error": @"Sequence does not support actionAddMarkerToAnchoredObject:"};
                return;
            }

            // Use the same primitive as the single-marker action, with one
            // named edit and deferred updates for the batch. The marker
            // instance is known at creation, even when times are duplicated.
            SEL beginSel = @selector(actionBegin:animationHint:deferUpdates:);
            SEL endSel = @selector(actionEnd:save:error:);
            SEL attachSel = @selector(addTimeMarker:toParent:withRange:changeDict:error:);
            SEL initSel = @selector(initWithDisplayName:);
            SEL defaultSel = @selector(defaultMarkerDisplayName);
            SEL todoSel = @selector(setIsTodo:);
            SEL chapterSel = @selector(setIsChapter:);
            SEL defaultFlagSel = @selector(setDisplayNameIsDefault:);
            Class markerClass = objc_getClass("FFAnchoredTimeMarker");
            Class objectClass = objc_getClass("FFAnchoredObject");
            BOOL grouped = [sequence respondsToSelector:beginSel] && [sequence respondsToSelector:endSel] &&
                [sequence respondsToSelector:defaultSel] && [objectClass respondsToSelector:attachSel] &&
                [markerClass instancesRespondToSelector:initSel] &&
                [markerClass instancesRespondToSelector:todoSel] &&
                [markerClass instancesRespondToSelector:chapterSel] &&
                [markerClass instancesRespondToSelector:defaultFlagSel];
            NSString *defaultName = grouped ? ((id (*)(id, SEL))objc_msgSend)(sequence, defaultSel) : nil;
            grouped = grouped && defaultName != nil;
            NSString *editName = @"Add Markers";
            SEL markersSel = @selector(timeMarkersForItem:atTime:);

            int32_t ts = frameDur.timescale;
            NSUInteger applied = 0;
            NSMutableArray *results = [NSMutableArray arrayWithCapacity:markers.count];
            BOOL editOpen = NO, commit = NO;
            NSError *commitError = nil;
            @try {
            for (id entry in markers) {
                NSDictionary *m = [entry isKindOfClass:[NSDictionary class]] ? entry : nil;
                NSNumber *time = m[@"time"];
                NSString *name = [m[@"name"] isKindOfClass:[NSString class]] ? m[@"name"] : nil;
                NSString *kind = [m[@"kind"] isKindOfClass:[NSString class]] ? m[@"kind"] : nil;
                double t = [time isKindOfClass:[NSNumber class]] ? time.doubleValue : NAN;
                // Round so a frame time given in seconds does not fall into the frame before it.
                double ticks = round(t * ts);
                if (!(ticks >= -0x1p63 && ticks < 0x1p63)) {
                    [results addObject:@{@"time": [NSNull null], @"success": @NO, @"error": @"Invalid marker time"}];
                    continue;
                }
                BOOL isToDo = [kind isEqualToString:@"todo"];
                BOOL isChapter = [kind isEqualToString:@"chapter"];

                id targetClip = nil;
                // Inputs are relative to the beginning of the active storyline.
                CMTime markerTime = CMTimeAdd(timelineStart, CMTimeMake((int64_t)ticks, ts));
                CMTimeRange range = SpliceKit_projectMarkerRange(root, markerTime, frameDur, &targetClip);
                if (!CMTIMERANGE_IS_VALID(range)) {
                    [results addObject:@{@"time": @(t), @"success": @NO,
                        @"error": @"No clip at marker time or could not resolve its local time"}];
                    continue;
                }
                NSError *err = nil;
                NSString *nameError = nil;
                BOOL ok;
                if (grouped) {
                    if (!editOpen) {
                        ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(sequence, beginSel, editName, nil, YES);
                        editOpen = YES;
                    }
                    id marker = [(id<SpliceKit_TimeMarkerConstruction>)[markerClass alloc]
                        initWithDisplayName:name.length > 0 ? name : defaultName];
                    ok = marker && ((BOOL (*)(id, SEL, id, id, CMTimeRange, id, NSError **))objc_msgSend)(
                        objectClass, attachSel, marker, targetClip, range, nil, &err);
                    if (ok) {
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(marker, defaultFlagSel, name.length == 0);
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(marker, todoSel, isToDo);
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(marker, chapterSel, isChapter);
                    }
                } else {
                    ok = ((BOOL (*)(id, SEL, id, BOOL, BOOL, CMTimeRange, NSError **))objc_msgSend)(
                        sequence, addSel, targetClip, isToDo, isChapter, range, &err);
                    if (ok && name.length > 0) {
                        NSSet *found = [objectClass respondsToSelector:markersSel]
                            ? ((id (*)(id, SEL, id, CMTime))objc_msgSend)(objectClass, markersSel, targetClip, range.start)
                            : nil;
                        // With several markers at this time the new one is unknown.
                        nameError = found.count == 1
                            ? SpliceKit_renameMarker(sequence, found.anyObject, name) : @"Added marker not found on clip";
                    }
                }
                if (ok) {
                    applied++;
                    NSMutableDictionary *added = [@{@"time": @(t), @"success": @YES} mutableCopy];
                    if (nameError) added[@"nameError"] = nameError;
                    else if (name.length > 0) added[@"name"] = name;
                    [results addObject:added];
                } else {
                    [results addObject:@{@"time": @(t), @"success": @NO,
                        @"error": err.localizedDescription ?: @"Marker could not be added"}];
                }
            }
            commit = applied > 0;
            } @finally {
                if (editOpen) {
                    commit = ((BOOL (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(
                        sequence, endSel, editName, commit, &commitError) && commit;
                }
            }
            if (editOpen && applied > 0 && !commit) {
                result = @{@"error": commitError.localizedDescription ?: @"Failed to commit markers"};
                return;
            }

            NSMutableDictionary *response = [@{
                @"status": @"ok",
                @"count": @(markers.count),
                @"applied": @(applied),
                @"markers": results,
            } mutableCopy];
            if (grouped) response[@"undoSteps"] = @(applied > 0 ? 1 : 0);
            result = response;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to add markers"};
}

static id SpliceKit_editTimelineView(id timeline) {
    return [timeline respondsToSelector:@selector(timelineView)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(timelineView)) : nil;
}

BOOL SpliceKit_editTimelineIsPaused(id timeline) {
    id view = SpliceKit_editTimelineView(timeline);
    return [view respondsToSelector:@selector(playing)] &&
        !((BOOL (*)(id, SEL))objc_msgSend)(view, @selector(playing));
}

enum { SpliceKitBladeIncludeConnectedItems = 3 };

static BOOL SpliceKit_newBladeBoundary(id root, CMTime probe, CMTime from, CMTime through, NSSet *before) {
    if (!before) return NO;
    NSSet *after = SpliceKit_itemsAtTime(root, probe, SpliceKitBladeIncludeConnectedItems);
    SEL rangeSel = @selector(clippedRangeInContainerSpace:);
    for (id item in after) {
        if ([before containsObject:item] || ![item respondsToSelector:rangeSel]) continue;
        CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(item, rangeSel, root);
        if (CMTIME_IS_NUMERIC(range.start) && CMTimeCompare(range.start, from) >= 0 &&
            CMTimeCompare(range.start, through) <= 0) return YES;
    }
    return NO;
}

static BOOL SpliceKit_bladeThroughTimeline(id timeline, id root, CMTime target, CMTime frame, NSString **error) {
    if (!SpliceKit_setEditPlayhead(timeline, target) ||
        !SpliceKit_waitForEditPlayhead(timeline, target, 0.03)) {
        if (error) *error = @"Playhead did not reach cut time";
        return NO;
    }

    CMTime probe = target;
    CMTime skim = SpliceKit_readEditTime(timeline, @selector(skimmingTime));
    if (CMTIME_IS_NUMERIC(skim) && SpliceKit_editTimelineIsPaused(timeline)) probe = skim;
    CMTime previous = CMTimeSubtract(probe, frame);
    CMTime next = CMTimeAdd(probe, frame);
    NSSet *before = SpliceKit_itemsAtTime(root, probe, SpliceKitBladeIncludeConnectedItems);
    NSSet *beforeNext = SpliceKit_itemsAtTime(root, next, SpliceKitBladeIncludeConnectedItems);
    NSDictionary *response = SpliceKit_handleTimelineAction(@{@"action": @"blade"});
    if (!response || response[@"error"]) {
        if (error) *error = response[@"error"] ?: @"Blade action failed";
        return NO;
    }

    // A responder accepting the action is not evidence of a cut. Compare
    // identities both at the requested time and one frame later in case FCP
    // conformed an unaligned request before splitting.
    BOOL changed = SpliceKit_spinUntil(0.03, ^BOOL{
        return SpliceKit_newBladeBoundary(root, probe, previous, next, before) ||
            SpliceKit_newBladeBoundary(root, next, previous, next, beforeNext);
    });
    if (!changed && error) *error = @"No new edit point at cut time";
    return changed;
}

static BOOL SpliceKit_canDirectBlade(id timeline) {
    if (!SpliceKit_editTimelineIsPaused(timeline) ||
        ![timeline respondsToSelector:@selector(isToolSkimming)] ||
        ![timeline respondsToSelector:@selector(selectedItems:)] ||
        ![timeline respondsToSelector:@selector(selectedRangesOfMedia)] ||
        ((BOOL (*)(id, SEL))objc_msgSend)(timeline, @selector(isToolSkimming)) ||
        [((id (*)(id, SEL, BOOL))objc_msgSend)(timeline, @selector(selectedItems:), NO) count] != 0 ||
        [((id (*)(id, SEL))objc_msgSend)(timeline, @selector(selectedRangesOfMedia)) count] != 0)
        return NO;

    // Blade cuts at skimmingTime while paused; direct cuts are only
    // equivalent when that still follows the playhead.
    CMTime skim = SpliceKit_readEditTime(timeline, @selector(skimmingTime));
    CMTime playhead = SpliceKit_readEditTime(timeline, @selector(playheadTime));
    return CMTIME_IS_NUMERIC(skim) && CMTIME_IS_NUMERIC(playhead) && CMTimeCompare(skim, playhead) == 0;
}

static id SpliceKit_directBladeItem(id timeline, id root, CMTime target) {
    // Match Flexo's candidate query for Blade without a selection. When it
    // finds multiple candidates, leave the playhead-dependent routing to FCP.
    static NSSet *types;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        types = [NSSet setWithArray:@[@"clip", @"angle", @"transition", @"stack",
                                     @"component", @"audioComponent", @"collection"]];
    });
    SEL itemsSel = @selector(itemsAtTime:ofItemTypes:iterationFlags:);
    SEL audioSel = @selector(itemIsAudioComponent:);
    if (![root respondsToSelector:itemsSel] || ![root respondsToSelector:@selector(isMultiAngle)] ||
        ((BOOL (*)(id, SEL))objc_msgSend)(root, @selector(isMultiAngle)) ||
        ![timeline respondsToSelector:audioSel]) return nil;

    NSSet *items = ((id (*)(id, SEL, CMTime, id, int))objc_msgSend)(root, itemsSel, target, types, 12);
    if (items.count != 1) return nil;
    id item = items.anyObject;
    SEL rangeSel = @selector(clippedRangeInContainerSpace:);
    if (![item respondsToSelector:@selector(container)] ||
        ![item respondsToSelector:@selector(isTransition)] ||
        ![item respondsToSelector:rangeSel] ||
        ((id (*)(id, SEL))objc_msgSend)(item, @selector(container)) != root ||
        ((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(isTransition)) ||
        ((BOOL (*)(id, SEL, id))objc_msgSend)(timeline, audioSel, item)) return nil;
    CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(item, rangeSel, root);
    return CMTimeRangeContainsTime(range, target) ? item : nil;
}

NSDictionary *SpliceKit_handleBladeAtTimes(NSDictionary *params) {
    NSArray *times = params[@"times"];
    if (![times isKindOfClass:[NSArray class]]) {
        return @{@"error": @"times array required (list of seconds, e.g. [3.0, 6.0, 9.0])"};
    }
    for (id number in times) {
        if (![number isKindOfClass:[NSNumber class]] || !isfinite([number doubleValue])) {
            return @{@"error": @"times must contain finite numbers"};
        }
    }
    if (times.count == 0) {
        return @{@"status": @"ok", @"count": @0, @"applied": @0, @"cuts": @[], @"undoSteps": @0};
    }

    // Sort times ascending so we blade left-to-right (avoids offset issues)
    NSArray *sortedTimes = [times sortedArrayUsingSelector:@selector(compare:)];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            id root = [timeline respondsToSelector:@selector(rootItem)]
                ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) : nil;
            if (!sequence || !root) { result = @{@"error": @"No active timeline sequence"}; return; }
            SEL rangeSel = @selector(clippedRange);
            if (![sequence respondsToSelector:rangeSel]) {
                result = @{@"error": @"Cannot read timeline bounds"};
                return;
            }
            CMTimeRange bounds = ((CMTimeRange (*)(id, SEL))STRET_MSG)(sequence, rangeSel);
            CMTime end = CMTimeRangeGetEnd(bounds);
            CMTime frame = SpliceKit_readEditTime(sequence, @selector(frameDuration));
            if (!CMTIME_IS_NUMERIC(frame) || frame.value <= 0) frame = CMTimeMake(1, 24);
            int32_t scale = frame.timescale;

            SEL beginSel = @selector(actionBeginEditing);
            SEL endSel = @selector(actionEndEditing:error:);
            SEL splitSel = @selector(actionSplitItems:atTime:forContainer:error:);
            SEL canSplitSel = @selector(actionCanSplitItems:atTime:forContainer:);
            SEL undoHandlerSel = @selector(undoHandler);
            id undoHandler = [sequence respondsToSelector:undoHandlerSel]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, undoHandlerSel) : nil;
            NSUndoManager *undo = [undoHandler respondsToSelector:@selector(undoManager)]
                ? ((id (*)(id, SEL))objc_msgSend)(undoHandler, @selector(undoManager)) : nil;
            BOOL supportsDirectBlade = undo.isUndoRegistrationEnabled &&
                [root respondsToSelector:@selector(containedItems)] &&
                [sequence respondsToSelector:beginSel] && [sequence respondsToSelector:endSel] &&
                [sequence respondsToSelector:splitSel] && [sequence respondsToSelector:canSplitSel];
            BOOL canSplitDirectly = supportsDirectBlade && SpliceKit_canDirectBlade(timeline);

            NSUInteger applied = 0;
            __block NSUInteger undoSteps = 0;
            NSMutableArray *results = [NSMutableArray arrayWithCapacity:sortedTimes.count];
            __block BOOL editOpen = NO, changed = NO;
            __block CMTime lastDirectTime = kCMTimeInvalid;
            __block NSString *commitFailure = nil;
            void (^closeEdit)(void) = ^{
                if (!editOpen) return;
                editOpen = NO;
                NSError *commitError = nil;
                BOOL saved = NO;
                @try {
                    if (changed && [sequence respondsToSelector:@selector(forceUpdate)]) {
                        ((void (*)(id, SEL))objc_msgSend)(sequence, @selector(forceUpdate));
                    }
                } @finally {
                    @try {
                        saved = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(
                            sequence, endSel, changed, &commitError);
                        if (saved && changed) [undo setActionName:@"Blade at Times"];
                    } @finally {
                        [undo endUndoGrouping];
                    }
                }
                if (changed && !saved) {
                    commitFailure = commitError.localizedDescription ?: @"Failed to commit cuts";
                    return;
                }
                if (changed) {
                    undoSteps++;
                    if ([timeline respondsToSelector:@selector(reloadTimelineView:)]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(timeline, @selector(reloadTimelineView:), nil);
                    }
                }
                changed = NO;
                SpliceKit_setEditPlayhead(timeline, lastDirectTime);
            };

            @try {
                for (NSNumber *number in sortedTimes) {
                    double ticks = number.doubleValue * scale;
                    CMTime target = ticks >= -0x1p63 && ticks < 0x1p63
                        ? CMTimeMake((int64_t)ticks, scale) : kCMTimeInvalid;
                    NSString *error = nil;
                    BOOL ok = NO;
                    if (!CMTIME_IS_NUMERIC(target) || !CMTIME_IS_NUMERIC(end) ||
                        CMTimeCompare(target, bounds.start) <= 0 || CMTimeCompare(target, end) >= 0) {
                        error = @"Time is outside the sequence or at a sequence boundary";
                    } else {
                        id item = canSplitDirectly ? SpliceKit_directBladeItem(timeline, root, target) : nil;
                        if (!item) {
                            // Don't pump the UI run loop inside a native edit.
                            closeEdit();
                            if (commitFailure) break;
                            ok = SpliceKit_bladeThroughTimeline(timeline, root, target, frame, &error);
                            if (ok) undoSteps++;
                            canSplitDirectly = supportsDirectBlade && SpliceKit_canDirectBlade(timeline);
                        } else {
                            lastDirectTime = target;
                            NSArray *items = @[item];
                            if (((BOOL (*)(id, SEL, id, CMTime, id))objc_msgSend)(
                                    sequence, canSplitSel, items, target, root)) {
                                if (!editOpen) {
                                    [undo beginUndoGrouping];
                                    @try {
                                        ((void (*)(id, SEL))objc_msgSend)(sequence, beginSel);
                                        editOpen = YES;
                                    } @finally {
                                        if (!editOpen) [undo endUndoGrouping];
                                    }
                                }
                                NSUInteger before = [((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems)) count];
                                NSError *splitError = nil;
                                BOOL split = ((BOOL (*)(id, SEL, id, CMTime, id, NSError **))objc_msgSend)(
                                    sequence, splitSel, items, target, root, &splitError);
                                ok = split && [((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems)) count] > before;
                                changed = changed || ok;
                                error = splitError.localizedDescription;
                            } else if (!editOpen) {
                                SpliceKit_setEditPlayhead(timeline, target);
                            }
                        }
                    }
                    if (ok) {
                        applied++;
                        [results addObject:@{@"time": number, @"success": @YES}];
                    } else {
                        [results addObject:@{@"time": number, @"success": @NO,
                            @"error": error ?: @"No new edit point at cut time"}];
                    }
                }
            } @finally {
                closeEdit();
            }
            if (commitFailure) {
                result = @{@"error": commitFailure};
                return;
            }

            result = @{
                @"status": @"ok",
                @"count": @(sortedTimes.count),
                @"applied": @(applied),
                @"cuts": results,
                @"undoSteps": @(undoSteps),
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to blade at times"};
}

// Batch timeline/playback actions executed server-side (no per-action round-trip)
NSDictionary *SpliceKit_handleBatchActions(NSDictionary *params) {
    NSArray *actions = params[@"actions"];
    if (![actions isKindOfClass:[NSArray class]] || actions.count == 0) {
        return @{@"error": @"actions array required"};
    }

    BOOL onMain = [NSThread isMainThread];
    NSMutableArray *results = [NSMutableArray arrayWithCapacity:actions.count];
    NSMutableArray *errors = [NSMutableArray array];
    NSUInteger executed = 0;

    for (id entry in actions) {
        NSString *summary = @"invalid action";
        NSString *type = @"";
        NSString *actionName = @"";
        NSString *failure = nil;
        NSString *timeout = nil;
        NSInteger completedRepeats = 0;
        @try {
            if (![entry isKindOfClass:[NSDictionary class]]) {
                failure = @"Action must be an object";
            } else {
                NSDictionary *act = entry;
                type = [act[@"type"] isKindOfClass:[NSString class]] ? act[@"type"] : (act[@"type"] ? @"" : @"timeline");
                actionName = [act[@"action"] isKindOfClass:[NSString class]] ? act[@"action"] : @"";
                BOOL playback = [type isEqualToString:@"playback"];
                if ([type isEqualToString:@"wait"]) {
                    double secs = [act[@"seconds"] doubleValue];
                    if (secs <= 0) secs = 0.5;
                    summary = [NSString stringWithFormat:@"wait %.2fs", secs];
                    if (!isfinite(secs)) {
                        failure = @"Wait duration must be finite";
                    } else if (onMain) {
                        SpliceKit_spinUntil(secs, ^BOOL{ return NO; });
                    } else {
                        [NSThread sleepForTimeInterval:secs];
                    }
                } else if (playback || [type isEqualToString:@"timeline"]) {
                    NSInteger repeat = [act[@"repeat"] integerValue];
                    repeat = MAX(1, repeat);
                    summary = [NSString stringWithFormat:@"%@.%@%@", type, actionName,
                               repeat > 1 ? [NSString stringWithFormat:@" x%ld", (long)repeat] : @""];
                    if (actionName.length == 0) {
                        failure = @"Action name required";
                    } else {
                        NSDictionary *actionParams = @{@"action": actionName};
                        while (completedRepeats < repeat) {
                            NSInteger remaining = repeat - completedRepeats;
                            __block NSInteger finished = 0;
                            __block NSString *chunkFailure = nil;
                            SpliceKit_executeOnMainThread(^{
                                if (playback && SpliceKit_tryStepFrames(actionName, remaining)) {
                                    finished = remaining;
                                    return;
                                }
                                NSProcessInfo *clock = [NSProcessInfo processInfo];
                                NSTimeInterval deadline = clock.systemUptime + 0.25;
                                do {
                                    @autoreleasepool {
                                        @try {
                                            NSDictionary *response = playback ? SpliceKit_handlePlayback(actionParams)
                                                                             : SpliceKit_handleTimelineAction(actionParams);
                                            if (!response || response[@"error"]) {
                                                chunkFailure = response[@"error"] ?: @"Action did not return a result";
                                                return;
                                            }
                                            finished++;
                                        } @catch (NSException *e) {
                                            chunkFailure = [NSString stringWithFormat:@"Exception: %@", e.reason];
                                            return;
                                        }
                                    }
                                } while (finished < remaining && clock.systemUptime < deadline);
                            });
                            // Only a returned dispatch can publish completed repeats.
                            completedRepeats += finished;
                            if (chunkFailure) {
                                failure = chunkFailure;
                                break;
                            }
                        }
                    }
                } else if ([type isEqualToString:@"seek"]) {
                    double secs = [act[@"seconds"] doubleValue];
                    summary = [NSString stringWithFormat:@"seek %.2fs", secs];
                    // The seek handler dispatches to the main thread once.
                    NSDictionary *response = SpliceKit_handlePlaybackSeek(@{@"seconds": @(secs)});
                    failure = response ? response[@"error"] : @"Seek did not return a result";
                } else {
                    summary = [NSString stringWithFormat:@"unknown type: %@", type];
                    failure = summary;
                }
            }
        } @catch (NSException *e) {
            SpliceKitRPCWaitStatus state = SpliceKit_getRPCWaitStatus();
            if (state == SpliceKitRPCWaitNotStarted || state == SpliceKitRPCWaitStillRunning) {
                // The timed-out block may still be editing; don't read its
                // outputs or schedule another block.
                timeout = e.reason;
                failure = timeout;
            } else {
                failure = [NSString stringWithFormat:@"Exception: %@", e.reason];
            }
        }
        NSUInteger index = results.count;
        [results addObject:summary];
        if (failure) {
            [errors addObject:@{@"index": @(index), @"type": type,
                                @"action": actionName, @"error": failure,
                                @"completedRepeats": @(completedRepeats)}];
        } else {
            executed++;
        }
        if (timeout) {
            return @{@"error": @{@"code": @(-32001), @"message": timeout, @"data": @{
                @"executed": @(executed), @"failed": @(errors.count), @"errors": errors,
                @"results": results, @"stoppedAt": @(index),
            }}};
        }
    }

    return @{
        @"status": @"ok",
        @"executed": @(executed),
        @"failed": @(errors.count),
        @"errors": errors,
        @"results": results,
    };
}

static NSUInteger SpliceKit_batchClipEffectCount(id clip, BOOL audio) {
    id stack = audio ? SpliceKit_mixerBusEffectStackForObject(clip) : SpliceKit_effectDragVideoEffectsTarget(clip);
    if (!audio && !stack && [clip respondsToSelector:@selector(effectStack)]) {
        stack = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(effectStack));
    }
    id effects = [stack respondsToSelector:@selector(effects)]
        ? ((id (*)(id, SEL))objc_msgSend)(stack, @selector(effects)) : nil;
    if (![effects respondsToSelector:@selector(count)] &&
        [stack respondsToSelector:@selector(visibleEffects)]) {
        effects = ((id (*)(id, SEL))objc_msgSend)(stack, @selector(visibleEffects));
    }
    if (!audio && ![effects respondsToSelector:@selector(count)] && [clip respondsToSelector:@selector(effects)]) {
        effects = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(effects));
    }
    return [effects respondsToSelector:@selector(count)] ? [effects count] : 0;
}

static CMTimeRange SpliceKit_batchClipRange(id item, id root) {
    SEL clippedSel = @selector(clippedRangeInContainerSpace:);
    if ([item respondsToSelector:clippedSel]) {
        // Clip and playhead coordinates must both be relative to the active
        // root item, including its nonzero timeline start.
        return ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(item, clippedSel, root);
    }
    SEL effectiveSel = @selector(effectiveRangeOfObject:);
    return [root respondsToSelector:effectiveSel]
        ? ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(root, effectiveSel, item)
        : kCMTimeRangeInvalid;
}

static NSArray *SpliceKit_batchClipSelection(id timeline) {
    SEL sel = @selector(selectedItems:includeItemBeforePlayheadIfLast:);
    if ([timeline respondsToSelector:sel]) {
        return ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, sel, NO, NO);
    }
    return [timeline respondsToSelector:@selector(selectedItems)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(selectedItems)) : nil;
}

NSDictionary *SpliceKit_handleBatchClipEdit(NSDictionary *params) {
    NSNumber *clipCount = params[@"clipCount"];
    if (![clipCount isKindOfClass:[NSNumber class]] || CFGetTypeID((__bridge CFTypeRef)clipCount) == CFBooleanGetTypeID()) {
        return @{@"error": @"clipCount must be a nonnegative integer"};
    }
    double count = clipCount.doubleValue;
    if (!(count >= 0 && count < 0x1p63 && floor(count) == count)) {
        return @{@"error": @"clipCount must be a nonnegative integer"};
    }
    NSUInteger limit = clipCount.unsignedIntegerValue ?: NSUIntegerMax;
    NSString *effectID = params[@"effectID"];
    NSString *name = params[@"name"];
    NSString *action = params[@"action"];
    if ((effectID != nil) + (name != nil) + (action != nil) != 1) {
        return @{@"error": @"Specify exactly one of effectID, name, or action"};
    }
    if ([@"" isEqual:effectID]) return @{@"error": @"effectID must not be empty"};
    NSString *selectorName = nil;
    if ([action isKindOfClass:[NSString class]]) selectorName = SpliceKit_colorCorrectionSelectorName(action);
    if (action && !selectorName) return @{@"error": @"Unsupported color correction action"};
    SEL correctionSelector = selectorName ? NSSelectorFromString(selectorName) : NULL;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            id spine = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) : nil;
            id root = [timeline respondsToSelector:@selector(rootItem)]
                ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) : spine;
            if (root != spine) {
                result = @{@"error": @"The opened clip has no primary storyline to edit. Go back to the project."};
                return;
            }
            NSArray *items = [spine respondsToSelector:@selector(containedItems)]
                ? ((id (*)(id, SEL))objc_msgSend)(spine, @selector(containedItems)) : nil;
            CMTime playhead = SpliceKit_readEditTime(timeline, @selector(playheadTime));
            if (!root || ![items isKindOfClass:[NSArray class]] || !CMTIME_IS_NUMERIC(playhead)) {
                result = @{@"error": @"Cannot read primary storyline or playhead"};
                return;
            }

            Class gapClass = objc_getClass("FFAnchoredGapGeneratorComponent");
            Class transitionClass = objc_getClass("FFAnchoredTransition");
            NSUInteger itemCount = items.count;
            id itemAtPlayhead = nil;
            NSUInteger first = 0;
            for (; first < itemCount; first++) {
                id item = items[first];
                CMTimeRange range = SpliceKit_batchClipRange(item, root);
                CMTime end = CMTimeRangeGetEnd(range);
                if (!CMTIME_IS_NUMERIC(end)) {
                    result = @{@"error": @"Cannot read primary-storyline item range"};
                    return;
                }
                if (CMTimeCompare(playhead, end) >= 0) continue;

                BOOL isGap = [item isKindOfClass:gapClass];
                BOOL isTransition = [item isKindOfClass:transitionClass];
                if (CMTimeRangeContainsTime(range, playhead) && (!itemAtPlayhead || isGap || isTransition)) {
                    itemAtPlayhead = item;
                }
                if (isGap || isTransition) continue;

                // A transition can overlap the outgoing clip's range.
                if (first + 1 < itemCount && [items[first + 1] isKindOfClass:transitionClass] &&
                    CMTimeRangeContainsTime(SpliceKit_batchClipRange(items[first + 1], root), playhead)) {
                    continue;
                }
                break;
            }
            if (first == itemCount) {
                result = @{@"error": @"No primary-storyline clip at or after the playhead"};
                return;
            }

            NSMutableArray *targets = [NSMutableArray arrayWithCapacity:MIN(limit, itemCount - first)];
            NSUInteger last = first;
            for (NSUInteger i = first; i < itemCount && targets.count < limit; i++) {
                id item = items[i];
                if ([item isKindOfClass:gapClass] || [item isKindOfClass:transitionClass]) continue;
                [targets addObject:item];
                last = i;
            }

            id nextItem = last + 1 < itemCount ? items[last + 1] : nil;
            CMTime nextTime = nextItem ? SpliceKit_batchClipRange(nextItem, root).start : kCMTimeInvalid;
            if (nextItem && (!CMTIME_IS_NUMERIC(nextTime) || ![timeline respondsToSelector:@selector(setPlayheadTime:)])) {
                result = @{@"error": @"Cannot move the playhead to the next storyline item"};
                return;
            }
            SEL setSelection = NSSelectorFromString(@"setSelectedItems:");
            if (![timeline respondsToSelector:setSelection]) setSelection = NSSelectorFromString(@"_setSelectedItems:");
            if (![timeline respondsToSelector:setSelection]) {
                result = @{@"error": @"Cannot set timeline selection"};
                return;
            }

            NSDictionary *effect = nil;
            if (!correctionSelector) {
                effect = SpliceKit_resolveEffectDescriptor(effectID, name, SpliceKitEffectScopeClip);
                if (effect[@"error"]) { result = effect; return; }
                if ([effect[@"type"] isEqualToString:@"effect.video.transition"]) {
                    result = @{@"error": @"A transition is not a clip effect"};
                    return;
                }
            }
            BOOL audio = [effect[@"type"] isEqualToString:@"effect.audio.effect"];
            __attribute__((objc_precise_lifetime)) NSMutableData *beforeCounts =
                [NSMutableData dataWithLength:targets.count * sizeof(NSUInteger)];
            NSUInteger *before = beforeCounts.mutableBytes;
            for (NSUInteger i = 0; i < targets.count; i++) {
                before[i] = SpliceKit_batchClipEffectCount(targets[i], audio);
            }

            BOOL handled = NO;
            NSString *applyError = nil;
            if (correctionSelector) {
                NSArray *previousSelection = SpliceKit_batchClipSelection(timeline);
                @try {
                    ((void (*)(id, SEL, id))objc_msgSend)(timeline, setSelection, targets);
                    NSArray *selection = SpliceKit_batchClipSelection(timeline);
                    if (selection.count != targets.count ||
                        (![selection isEqualToArray:targets] &&
                         ![[NSSet setWithArray:selection] isEqualToSet:[NSSet setWithArray:targets]])) {
                        result = @{@"error": @"Could not select exactly the target clips"};
                        return;
                    }
                    handled = [NSApp sendAction:correctionSelector to:timeline from:nil];
                } @finally {
                    if (!handled) {
                        ((void (*)(id, SEL, id))objc_msgSend)(timeline, setSelection, previousSelection ?: @[]);
                    }
                }
                if (!handled) { result = @{@"error": @"Color correction action was not handled"}; return; }
            } else {
                handled = SpliceKit_executeAddEffectCommand(effect[@"effectID"], targets, &applyError);
            }

            NSString *labelKey = action ? @"correction" : @"effect";
            NSString *label = action ?: effect[@"name"];
            NSMutableArray *results = [NSMutableArray arrayWithCapacity:targets.count];
            NSUInteger applied = 0;
            for (NSUInteger i = 0; i < targets.count; i++) {
                BOOL success = SpliceKit_batchClipEffectCount(targets[i], audio) > before[i];
                if (success) applied++;
                [results addObject:@{@"clip": @(i), @"success": @(success), labelKey: label}];
            }
            if (!handled && applied == 0) {
                result = @{@"error": applyError ?: [NSString stringWithFormat:@"Failed to apply effect '%@'", label]};
                return;
            }

            if (nextItem) SpliceKit_setEditPlayhead(timeline, nextTime);
            id finalSelection = nextItem ?: itemAtPlayhead;
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, setSelection, finalSelection ? @[finalSelection] : @[]);

            NSMutableDictionary *summary = [@{
                @"applied": @(applied), @"errors": @(targets.count - applied), @"total": @(targets.count),
                @"results": results, labelKey: label,
            } mutableCopy];
            if (effect) summary[@"effectID"] = effect[@"effectID"];
            result = summary;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to edit timeline clips"};
}

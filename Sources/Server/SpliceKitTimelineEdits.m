//
//  SpliceKitTimelineEdits.m
//  Builds timeline ranges and applies batch marker edits.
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

//
//  SpliceKitTransitions.m
//  Lists and applies Final Cut Pro transitions.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Transition Handlers
//
// List and apply FCP's 376+ built-in transitions. The freeze_extend option
// auto-extends clip edges with hold frames when there's not enough media overlap.
//
NSDictionary *SpliceKit_handleTransitionsList(NSDictionary *params) {
    NSString *filter = params[@"filter"];
    if (filter && ![filter isKindOfClass:[NSString class]]) return @{@"error": @"filter must be a string"};
    NSString *lowerFilter = filter.lowercaseString;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            Class ffEffect = objc_getClass("FFEffect");
            if (!ffEffect) { result = @{@"error": @"FFEffect class not found"}; return; }

            // Get all user-visible effect IDs
            id allIDs = ((id (*)(id, SEL))objc_msgSend)((id)ffEffect, @selector(userVisibleEffectIDs));
            if (!allIDs) { result = @{@"error": @"No effect IDs returned"}; return; }

            SEL typeSel = @selector(effectTypeForEffectID:);
            SEL nameSel = @selector(displayNameForEffectID:);
            SEL catSel = @selector(categoryForEffectID:);

            NSMutableArray *transitions = [NSMutableArray array];
            NSString *transitionType = @"effect.video.transition";

            for (NSString *effectID in allIDs) {
                @autoreleasepool {
                    id type = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, typeSel, effectID);
                    if (![type isKindOfClass:[NSString class]]) continue;
                    if (![(NSString *)type isEqualToString:transitionType]) continue;

                    id name = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, nameSel, effectID);
                    id category = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, catSel, effectID);

                    NSString *displayName = [name isKindOfClass:[NSString class]] ? (NSString *)name : @"Unknown";
                    NSString *catName = [category isKindOfClass:[NSString class]] ? (NSString *)category : @"";

                    if (lowerFilter.length > 0 && ![displayName.lowercaseString containsString:lowerFilter] &&
                        ![catName.lowercaseString containsString:lowerFilter]) continue;

                    [transitions addObject:@{
                        @"name": displayName,
                        @"effectID": effectID,
                        @"category": catName,
                    }];
                }
            }

            // Get the current default
            id defaultID = ((id (*)(id, SEL))objc_msgSend)((id)ffEffect,
                @selector(defaultVideoTransitionEffectID));
            NSString *defaultName = @"";
            if (defaultID) {
                id dn = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, nameSel, defaultID);
                if ([dn isKindOfClass:[NSString class]]) defaultName = dn;
            }

            result = @{
                @"transitions": transitions,
                @"count": @(transitions.count),
                @"defaultTransition": @{
                    @"name": defaultName,
                    @"effectID": defaultID ?: @"",
                },
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    [result[@"transitions"] sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] compare:b[@"name"]];
    }];
    return result ?: @{@"error": @"Failed to list transitions"};
}

NSDictionary *SpliceKit_handleTransitionsApply(NSDictionary *params) {
    NSString *effectID = params[@"effectID"];
    NSString *name = params[@"name"];
    BOOL freezeExtend = params[@"freezeExtend"] ? [params[@"freezeExtend"] boolValue] : YES;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSDictionary *effect = SpliceKit_resolveEffectDescriptor(effectID, name, SpliceKitEffectScopeTransition);
            if (effect[@"error"]) { result = effect; return; }
            NSString *resolvedID = effect[@"effectID"];
            Class ffEffect = objc_getClass("FFEffect");

            // Save the current default transition
            id originalDefault = ((id (*)(id, SEL))objc_msgSend)((id)ffEffect,
                @selector(defaultVideoTransitionEffectID));

            // Set the new default via NSUserDefaults
            [[NSUserDefaults standardUserDefaults] setObject:resolvedID
                                                      forKey:@"FFDefaultVideoTransition"];

            // Call addTransition: on the timeline module
            id timelineModule = SpliceKit_getActiveTimelineModule();
            if (!timelineModule) {
                // Restore default
                if (originalDefault) {
                    [[NSUserDefaults standardUserDefaults] setObject:originalDefault
                                                              forKey:@"FFDefaultVideoTransition"];
                }
                result = @{@"error": @"No active timeline module"};
                return;
            }

            NSUInteger transitionsBefore = SpliceKit_transitionCount(timelineModule);

            // When freezeExtend is enabled, detect whether the clips at the edit
            // point are shorter than the default transition duration.  If so,
            // temporarily reduce the duration via NSUserDefaults so that FCP's
            // internal range calculations can succeed, and pre-force overlapType=2
            // so FCP uses freeze-frame paths on the very first pass (avoiding the
            // "not enough extra media" dialog entirely when possible).
            if (freezeExtend) {
                // Freeze-extend auto-hold is disabled pending further development.
                // Just set the fallback auto-accept flag for the API path.
                sFreezeExtendPendingAutoAccept = YES;
                sFreezeExtendDidApply = NO;
            }
            if (NO && freezeExtend) {
                // DISABLED: Add hold-frame media handles to short clips BEFORE adding the
                // transition. retimeHold: (Shift+H) adds a hold
                // segment to a clip's retime curve, extending its available media
                // with frozen edge frames. We then trim the clip back to its
                // original duration — the hold frames become hidden handles that
                // FCP uses for the transition overlap.
                double frame = SpliceKit_transitionFrameDurationSeconds(timelineModule);
                double defaultDur = SpliceKit_defaultTransitionDurationSeconds(timelineModule);
                double halfTransition = defaultDur / 2.0;
                double editPointTime = SpliceKit_transitionCurrentTimeSeconds(timelineModule);

                // Scan adjacent clips via sequence->primaryObject->containedItems
                id sequence = [timelineModule respondsToSelector:@selector(sequence)]
                    ? ((id (*)(id, SEL))objc_msgSend)(timelineModule, @selector(sequence))
                    : nil;
                id primaryObj = nil;
                NSArray *items = nil;
                if (sequence) {
                    primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                        : nil;
                    if (primaryObj && [primaryObj respondsToSelector:@selector(containedItems)])
                        items = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));
                }

                SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
                BOOL canGetRange = primaryObj && [primaryObj respondsToSelector:erSel];
                Class transCls = objc_getClass("FFAnchoredTransition");

                typedef struct { double start; double end; double dur; } ClipInfo;
                ClipInfo leftInfo = {0, 0, DBL_MAX};
                ClipInfo rightInfo = {0, 0, DBL_MAX};

                if (canGetRange && [items isKindOfClass:[NSArray class]]) {
                    for (id item in items) {
                        if (transCls && [item isKindOfClass:transCls]) continue;
                        @try {
                            SpliceKit_CMTimeRange range =
                                ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(
                                    primaryObj, erSel, item);
                            if (range.duration.timescale <= 0 || range.duration.value <= 0) continue;
                            double s = (double)range.start.value / (double)range.start.timescale;
                            double d = (double)range.duration.value / (double)range.duration.timescale;
                            double e = s + d;
                            if (fabs(e - editPointTime) < frame * 2.0 && d < leftInfo.dur)
                                leftInfo = (ClipInfo){s, e, d};
                            if (fabs(s - editPointTime) < frame * 2.0 && d < rightInfo.dur)
                                rightInfo = (ClipInfo){s, e, d};
                        } @catch (NSException *ex) { continue; }
                    }
                }

                SEL holdSel = NSSelectorFromString(@"retimeHold:");
                BOOL canHold = [timelineModule respondsToSelector:holdSel];
                BOOL didExtend = NO;

                // Extend clips that are shorter than the transition half-overlap
                for (int side = 0; side < 2; side++) {
                    ClipInfo info = (side == 0) ? rightInfo : leftInfo;
                    if (info.dur >= halfTransition || info.dur >= DBL_MAX) continue;
                    if (!canHold) continue;

                    // Position playhead inside the short clip
                    double seekTime = info.start + (info.dur / 2.0);
                    SpliceKit_transitionSeekToSeconds(timelineModule, seekTime);

                    // Select the clip at the playhead
                    SpliceKit_sendTimelineSimpleAction(timelineModule, @"selectClipAtPlayhead:");
                    [[NSRunLoop currentRunLoop] runUntilDate:
                        [NSDate dateWithTimeIntervalSinceNow:0.1]];

                    // Apply retimeHold — adds hold-frame segment extending the
                    // clip's available media with frozen edge frames
                    SpliceKit_log(@"[FreezeExtend] Applying retimeHold to %s clip "
                        @"(dur=%.4f < halfTransition=%.4f) at %.4fs",
                        side == 0 ? "right" : "left", info.dur, halfTransition, seekTime);
                    ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, holdSel, nil);
                    [[NSRunLoop currentRunLoop] runUntilDate:
                        [NSDate dateWithTimeIntervalSinceNow:0.3]];

                    // Trim the clip back to its original end time so the hold
                    // frames become hidden media handles. Select the clip, seek
                    // to its original end, and trim.
                    SpliceKit_sendTimelineSimpleAction(timelineModule, @"selectClipAtPlayhead:");
                    SpliceKit_transitionSeekToSeconds(timelineModule, info.end);
                    SpliceKit_sendTimelineSimpleAction(timelineModule, @"trimEnd:");
                    [[NSRunLoop currentRunLoop] runUntilDate:
                        [NSDate dateWithTimeIntervalSinceNow:0.2]];

                    SpliceKit_log(@"[FreezeExtend] Hold applied and trimmed back to %.4fs", info.end);
                    didExtend = YES;
                }

                if (didExtend) {
                    // Deselect and navigate back to the edit point
                    SpliceKit_sendTimelineSimpleAction(timelineModule, @"deselectAll:");
                    SpliceKit_transitionSeekToSeconds(timelineModule, MAX(0, editPointTime - frame));
                    SpliceKit_sendTimelineSimpleAction(timelineModule, @"nextEdit:");
                    [[NSRunLoop currentRunLoop] runUntilDate:
                        [NSDate dateWithTimeIntervalSinceNow:0.2]];
                    SpliceKit_log(@"[FreezeExtend] Repositioned at edit point");
                    transitionsBefore = SpliceKit_transitionCount(timelineModule);
                }

                // Fallback auto-accept in case FCP still shows the dialog
                sFreezeExtendPendingAutoAccept = YES;
                sFreezeExtendDidApply = NO;
            }

            SEL addSel = @selector(addTransition:);
            if ([timelineModule respondsToSelector:addSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(timelineModule, addSel, nil);
            } else {
                [[NSApplication sharedApplication] sendAction:addSel to:nil from:nil];
            }

            BOOL inserted = SpliceKit_waitForTransitionInsertion(
                timelineModule, transitionsBefore, freezeExtend ? 2.0 : 0.5);
            BOOL freezeExtended = sFreezeExtendDidApply;
            sFreezeExtendDidApply = NO;
            SpliceKit_clearFreezeExtendTransientState();

            // Restore the original default transition
            if (originalDefault) {
                [[NSUserDefaults standardUserDefaults] setObject:originalDefault
                                                          forKey:@"FFDefaultVideoTransition"];
            }

            if (!inserted) {
                result = @{@"error": @"No transition was inserted at the current edit point"};
                return;
            }

            result = @{
                @"status": @"ok",
                @"transition": effect[@"name"],
                @"effectID": resolvedID,
                @"freezeExtended": @(freezeExtended),
            };
        } @catch (NSException *e) {
            sFreezeExtendDidApply = NO;
            SpliceKit_clearFreezeExtendTransientState();
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result ?: @{@"error": @"Failed to apply transition"};
}

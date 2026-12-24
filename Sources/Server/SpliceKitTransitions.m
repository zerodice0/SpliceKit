//
//  SpliceKitTransitions.m
//  transitions.* handlers, and lookup of the clips around an edit point.
//

#import "SpliceKitServerInternal.h"

double SpliceKit_transitionFrameDurationSeconds(id timeline) {
    double seconds = 1.0 / 30.0;
    SEL seqSel = @selector(sequence);
    if ([timeline respondsToSelector:seqSel]) {
        id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel);
        SEL fdSel = NSSelectorFromString(@"frameDuration");
        if (sequence && [sequence respondsToSelector:fdSel]) {
            SpliceKit_CMTime fd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, fdSel);
            if (fd.timescale > 0 && fd.value > 0) {
                seconds = (double)fd.value / (double)fd.timescale;
            }
        }
    }
    return MAX(seconds, 1.0 / 120.0);
}

double SpliceKit_transitionCurrentTimeSeconds(id timeline) {
    SEL currentTimeSel = NSSelectorFromString(@"currentSequenceTime");
    if (![timeline respondsToSelector:currentTimeSel]) return 0.0;
    SpliceKit_CMTime t = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(timeline, currentTimeSel);
    if (t.timescale <= 0) return 0.0;
    return (double)t.value / (double)t.timescale;
}

BOOL SpliceKit_transitionSeekToSeconds(id timeline, double seconds) {
    if (!timeline) return NO;

    int32_t timescale = 24000;
    SEL seqSel = @selector(sequence);
    if ([timeline respondsToSelector:seqSel]) {
        id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel);
        SEL fdSel = NSSelectorFromString(@"frameDuration");
        if (sequence && [sequence respondsToSelector:fdSel]) {
            SpliceKit_CMTime fd = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(sequence, fdSel);
            if (fd.timescale > 0) timescale = fd.timescale;
        }
    }

    SEL setSel = @selector(setPlayheadTime:);
    if (![timeline respondsToSelector:setSel]) return NO;

    SpliceKit_CMTime targetTime;
    targetTime.value = (int64_t)llround(seconds * (double)timescale);
    targetTime.timescale = timescale;
    targetTime.flags = 1;
    targetTime.epoch = 0;
    ((void (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(timeline, setSel, targetTime);
    return YES;
}

BOOL SpliceKit_sendTimelineSimpleAction(id timeline, NSString *selectorName) {
    if (!timeline || selectorName.length == 0) return NO;
    SEL sel = NSSelectorFromString(selectorName);
    if (![timeline respondsToSelector:sel]) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(timeline, sel, nil);
    return YES;
}

BOOL SpliceKit_transitionGetItemBounds(id item, double *outStart, double *outEnd) {
    if (!item || !outStart || !outEnd) return NO;

    SEL startSel = @selector(timelineStartTime);
    SEL durSel = @selector(duration);
    if (![item respondsToSelector:startSel] || ![item respondsToSelector:durSel]) return NO;

    SpliceKit_CMTime start = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(item, startSel);
    SpliceKit_CMTime duration = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(item, durSel);
    if (start.timescale <= 0 || duration.timescale <= 0) return NO;

    *outStart = (double)start.value / (double)start.timescale;
    *outEnd = *outStart + ((double)duration.value / (double)duration.timescale);
    return YES;
}

BOOL SpliceKit_transitionGetItemBoundsInContext(id context, id item,
                                                       double *outStart, double *outEnd) {
    if (!item || !outStart || !outEnd) return NO;
    if (SpliceKit_transitionGetItemBounds(item, outStart, outEnd)) return YES;

    SEL rangeSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![context respondsToSelector:rangeSel]) return NO;

    SpliceKit_CMTimeRange range =
        ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(context, rangeSel, item);
    if (range.start.timescale <= 0 || range.duration.timescale <= 0) return NO;

    *outStart = (double)range.start.value / (double)range.start.timescale;
    *outEnd = *outStart + ((double)range.duration.value / (double)range.duration.timescale);
    return YES;
}

static NSArray *SpliceKit_transitionSelectedItems(id timeline) {
    if (!timeline) return nil;

    SEL richSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
    if ([timeline respondsToSelector:richSel]) {
        id items = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, richSel, NO, YES);
        if ([items isKindOfClass:[NSArray class]] && [(NSArray *)items count] > 0) {
            return items;
        }
    }

    SEL selSel = NSSelectorFromString(@"selectedItems");
    if ([timeline respondsToSelector:selSel]) {
        id items = ((id (*)(id, SEL))objc_msgSend)(timeline, selSel);
        if ([items isKindOfClass:[NSArray class]] && [(NSArray *)items count] > 0) {
            return items;
        }
    }

    return nil;
}

BOOL SpliceKit_transitionSelectItem(id timeline, id item) {
    if (!timeline || !item) return NO;

    SEL setSel = NSSelectorFromString(@"setSelectedItems:");
    if (![timeline respondsToSelector:setSel]) {
        setSel = NSSelectorFromString(@"_setSelectedItems:");
    }
    if (![timeline respondsToSelector:setSel]) return NO;

    ((void (*)(id, SEL, id))objc_msgSend)(timeline, setSel, @[item]);
    return YES;
}

static NSArray *SpliceKit_transitionRangeContexts(id timeline) {
    if (!timeline) return @[];

    NSMutableArray *contexts = [NSMutableArray array];

    SEL seqSel = @selector(sequence);
    id sequence = [timeline respondsToSelector:seqSel]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel)
        : nil;
    if (sequence) {
        SEL primarySel = @selector(primaryObject);
        if ([sequence respondsToSelector:primarySel]) {
            id primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, primarySel);
            if (primaryObj) [contexts addObject:primaryObj];
        }
        [contexts addObject:sequence];
    }

    [contexts addObject:timeline];
    return contexts;
}

static BOOL SpliceKit_transitionGetSelectedClipBounds(id timeline, double *outStart, double *outEnd) {
    if (!timeline || !outStart || !outEnd) return NO;

    NSArray *items = SpliceKit_transitionSelectedItems(timeline);
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return NO;

    id selectedItem = [items objectAtIndex:0];
    if (SpliceKit_transitionGetItemBounds(selectedItem, outStart, outEnd)) return YES;

    for (id context in SpliceKit_transitionRangeContexts(timeline)) {
        if (SpliceKit_transitionGetItemBoundsInContext(context, selectedItem, outStart, outEnd)) {
            return YES;
        }
    }

    return NO;
}

static NSArray *SpliceKit_transitionContainedItemsForSequence(id sequence) {
    if (!sequence) return nil;

    id itemsSource = nil;
    if ([sequence respondsToSelector:@selector(primaryObject)]) {
        id primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
        if (primaryObj && [primaryObj respondsToSelector:@selector(containedItems)]) {
            itemsSource = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));
        }
    }
    if (!itemsSource && [sequence respondsToSelector:@selector(containedItems)]) {
        itemsSource = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(containedItems));
    }

    return [itemsSource isKindOfClass:[NSArray class]] ? itemsSource : nil;
}

NSArray *SpliceKit_transitionContainedItems(id timeline) {
    if (!timeline) return nil;

    SEL seqSel = @selector(sequence);
    id sequence = [timeline respondsToSelector:seqSel]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel)
        : nil;
    return SpliceKit_transitionContainedItemsForSequence(sequence);
}

id SpliceKit_transitionFindRightClipInItems(NSArray *items, double timeSeconds, double frame) {
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return nil;
    Class transitionClass = objc_getClass("FFAnchoredTransition");
    id bestItem = nil;
    double bestStart = -DBL_MAX;
    for (id item in items) {
        if (transitionClass && [item isKindOfClass:transitionClass]) continue;

        NSString *className = NSStringFromClass([item class]) ?: @"";
        if ([className containsString:@"Gap"]) continue;

        double start = 0.0;
        double end = 0.0;
        if (!SpliceKit_transitionGetItemBounds(item, &start, &end)) continue;
        if (end < timeSeconds - (frame * 2.0)) continue;
        if (start > timeSeconds + (frame * 2.0)) continue;
        if (start > bestStart) {
            bestStart = start;
            bestItem = item;
        }
    }

    return bestItem;
}

id SpliceKit_transitionFindRightClipNearTime(id timeline, double timeSeconds, double frame) {
    return SpliceKit_transitionFindRightClipInItems(
        SpliceKit_transitionContainedItems(timeline), timeSeconds, frame);
}

static id SpliceKit_transitionFindLeftClipInItems(NSArray *items, double timeSeconds, double frame) {
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return nil;
    Class transitionClass = objc_getClass("FFAnchoredTransition");
    id bestItem = nil;
    double bestEnd = -DBL_MAX;
    for (id item in items) {
        if (transitionClass && [item isKindOfClass:transitionClass]) continue;

        NSString *className = NSStringFromClass([item class]) ?: @"";
        if ([className containsString:@"Gap"]) continue;

        double start = 0.0;
        double end = 0.0;
        if (!SpliceKit_transitionGetItemBounds(item, &start, &end)) continue;
        if (start > timeSeconds + (frame * 2.0)) continue;
        if (end > timeSeconds + (frame * 2.0)) continue;
        if (end > bestEnd) {
            bestEnd = end;
            bestItem = item;
        }
    }

    return bestItem;
}

id SpliceKit_transitionFindLeftClipNearTime(id timeline, double timeSeconds, double frame) {
    return SpliceKit_transitionFindLeftClipInItems(
        SpliceKit_transitionContainedItems(timeline), timeSeconds, frame);
}

NSArray *SpliceKit_transitionCandidateItems(id objects) {
    if (!objects) return @[];
    if ([objects isKindOfClass:[NSArray class]]) return (NSArray *)objects;
    if ([objects respondsToSelector:@selector(allObjects)]) {
        id all = ((id (*)(id, SEL))objc_msgSend)(objects, @selector(allObjects));
        if ([all isKindOfClass:[NSArray class]]) return (NSArray *)all;
    }
    return @[objects];
}

NSUInteger SpliceKit_transitionCount(id timeline) {
    NSArray *items = SpliceKit_transitionContainedItems(timeline);
    if (![items isKindOfClass:[NSArray class]]) return 0;

    Class transitionClass = objc_getClass("FFAnchoredTransition");
    NSUInteger count = 0;
    for (id item in items) {
        if (transitionClass && [item isKindOfClass:transitionClass]) {
            count++;
        }
    }
    return count;
}

BOOL SpliceKit_transitionExistsNearTime(id timeline, double timeSeconds, double tolerance) {
    NSArray *items = SpliceKit_transitionContainedItems(timeline);
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return NO;

    Class transitionClass = objc_getClass("FFAnchoredTransition");
    for (id item in items) {
        if (!(transitionClass && [item isKindOfClass:transitionClass])) continue;

        double start = 0.0;
        double end = 0.0;
        if (!SpliceKit_transitionGetItemBounds(item, &start, &end)) continue;
        if (start <= timeSeconds + tolerance && end >= timeSeconds - tolerance) {
            return YES;
        }
    }

    return NO;
}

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

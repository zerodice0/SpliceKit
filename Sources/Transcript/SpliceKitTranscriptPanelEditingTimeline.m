//
//  SpliceKitTranscriptPanelEditingTimeline.m
//  Aligns edits to frames and performs primary-storyline ripple deletions and word moves.
//

#import "SpliceKitTranscriptPanelInternal.h"

@implementation SpliceKitTranscriptPanel (TimelineEdits)

#pragma mark - Timeline Editing Operations
typedef struct {
    CMTimeRange range;
    NSUInteger request;
} SpliceKitTranscriptEditRange;

NSValue *SpliceKitTranscript_timeRange(double start, double end) {
    return [NSValue valueWithCMTimeRange:CMTimeRangeFromTimeToTime(
        CMTimeMakeWithSeconds(start, 1000000000), CMTimeMakeWithSeconds(end, 1000000000))];
}

static CMTime SpliceKitTranscript_snapTime(CMTime time, CMTime origin, CMTime frame, int inward) {
    double frames = CMTimeGetSeconds(CMTimeSubtract(time, origin)) / CMTimeGetSeconds(frame);
    double ticks = round(frames) * frame.value;
    if (!(ticks >= -0x1p63 && ticks < 0x1p63)) return kCMTimeInvalid;
    CMTime snapped = CMTimeAdd(origin, CMTimeMake((int64_t)ticks, frame.timescale));
    // Seconds cannot represent most frame boundaries exactly; do not trim a frame for that rounding.
    // Stay below the word placement tolerance so a word on the boundary still matches its clip.
    double offset = CMTimeGetSeconds(CMTimeSubtract(snapped, time));
    if (inward > 0 && offset < -0.0000005) return CMTimeAdd(snapped, frame);
    if (inward < 0 && offset > 0.0000005) return CMTimeSubtract(snapped, frame);
    return snapped;
}

static CMTimeRange SpliceKitTranscript_alignRange(CMTimeRange range, CMTimeRange bounds, CMTime frame,
                                                  BOOL preserveSpeech) {
    CMTime end = CMTimeRangeGetEnd(range), limit = CMTimeRangeGetEnd(bounds);
    if (!CMTIMERANGE_IS_VALID(range) || CMTIMERANGE_IS_EMPTY(range) ||
        !CMTIME_IS_NUMERIC(range.start) || !CMTIME_IS_NUMERIC(end) ||
        CMTimeCompare(end, bounds.start) <= 0 || CMTimeCompare(range.start, limit) >= 0) {
        return kCMTimeRangeInvalid;
    }
    CMTime start = SpliceKitTranscript_snapTime(range.start, bounds.start, frame, preserveSpeech ? 1 : 0);
    end = SpliceKitTranscript_snapTime(end, bounds.start, frame, preserveSpeech ? -1 : 0);
    if (!CMTIME_IS_NUMERIC(start) || !CMTIME_IS_NUMERIC(end)) return kCMTimeRangeInvalid;
    return CMTimeRangeFromTimeToTime(CMTimeMaximum(start, bounds.start), CMTimeMinimum(end, limit));
}

static int SpliceKitTranscript_compareEditRanges(const void *a, const void *b) {
    const SpliceKitTranscriptEditRange *left = a, *right = b;
    return (int)CMTimeCompare(CMTimeRangeGetEnd(left->range), CMTimeRangeGetEnd(right->range));
}

static NSUInteger SpliceKitTranscript_mergeEditRanges(const SpliceKitTranscriptEditRange *ranges,
                                                       NSUInteger end, CMTimeRange *merged) {
    NSUInteger i = end - 1;
    *merged = ranges[i].range;
    CMTime start = merged->start, limit = CMTimeRangeGetEnd(*merged);
    while (i > 0 && CMTimeCompare(CMTimeRangeGetEnd(ranges[i - 1].range), start) >= 0) {
        start = CMTimeMinimum(start, ranges[--i].range.start);
    }
    *merged = CMTimeRangeFromTimeToTime(start, limit);
    return i;
}

static CMTimeRange SpliceKitTranscript_rangeOfItem(id root, id item, SEL rangeForClip) {
    SEL selector = ((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(isTransition))
        ? @selector(effectiveRangeOfObject:) : rangeForClip;
    return ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(root, selector, item);
}

static NSRange SpliceKitTranscript_itemsForRange(id root, NSArray *items, CMTimeRange range, SEL rangeForClip) {
    NSUInteger lo = 0, hi = items.count;
    while (lo < hi) {
        NSUInteger mid = lo + (hi - lo) / 2;
        CMTimeRange extent = SpliceKitTranscript_rangeOfItem(root, items[mid], rangeForClip);
        if (!CMTIMERANGE_IS_VALID(extent)) return NSMakeRange(NSNotFound, 0);
        if (CMTimeCompare(CMTimeRangeGetEnd(extent), range.start) <= 0) lo = mid + 1;
        else hi = mid;
    }
    NSUInteger first = lo;
    CMTime cursor = range.start, end = CMTimeRangeGetEnd(range);
    while (lo < items.count) {
        CMTimeRange extent = SpliceKitTranscript_rangeOfItem(root, items[lo++], rangeForClip);
        CMTimeRange piece = CMTimeRangeGetIntersection(range, extent);
        if (!CMTIMERANGE_IS_VALID(piece) || CMTIMERANGE_IS_EMPTY(piece) ||
            CMTimeCompare(piece.start, cursor) != 0) break;
        cursor = CMTimeRangeGetEnd(piece);
        if (CMTimeCompare(cursor, end) == 0) return NSMakeRange(first, lo - first);
    }
    return NSMakeRange(NSNotFound, 0);
}

static BOOL SpliceKitTranscript_appendRangeSelection(id root, NSArray *items, NSRange itemRange, CMTimeRange range,
                                                      SEL rangeForClip, Class rangeClass, NSMutableArray *selection) {
    SEL toLocal = @selector(containerToLocalTimeRange:container:);
    SEL wrap = @selector(rangeAndObjectWithRange:andObject:);
    for (NSUInteger i = NSMaxRange(itemRange); i > itemRange.location;) {
        id item = items[--i];
        CMTimeRange extent = SpliceKitTranscript_rangeOfItem(root, item, rangeForClip);
        CMTimeRange piece = CMTimeRangeGetIntersection(range, extent);
        CMTimeRange local = ((CMTimeRange (*)(id, SEL, CMTimeRange, id))STRET_MSG)(item, toLocal, piece, root);
        if (!CMTIMERANGE_IS_VALID(local) || CMTIMERANGE_IS_EMPTY(local)) return NO;
        id entry = ((id (*)(id, SEL, CMTimeRange, id))objc_msgSend)(rangeClass, wrap, local, item);
        if (!entry) return NO;
        [selection addObject:entry];
    }
    return YES;
}

/// Deletes ranges on the primary storyline so Flexo handles connected clips through its native ripple rules.
static NSString *SpliceKitTranscript_rippleDeleteRanges(id timeline, NSArray<NSValue *> *requested,
        BOOL preserveSpeech, NSMutableIndexSet *deletedRequests, NSMutableArray<NSValue *> *appliedRanges,
        CMTime *timeRemoved) {
    if (!timeline) return @"No active timeline";
    SEL frameSel = @selector(sequenceFrameDuration);
    SEL rangeForClip = @selector(effectiveRangeOfObjectClippedByTransitions:);
    SEL wrap = @selector(rangeAndObjectWithRange:andObject:);
    SEL remove = @selector(actionRemoveEditsForRanges:replaceWithGap:removeOperation:rootItem:error:);
    Class rangeClass = objc_getClass("FigTimeRangeAndObject");
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    id root = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem));
    if (!root || root != ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) ||
        ((BOOL (*)(id, SEL))objc_msgSend)(root, @selector(isMultiAngle))) {
        return @"Open a project’s primary storyline to delete transcript ranges";
    }
    if (![timeline respondsToSelector:frameSel] || ![root respondsToSelector:rangeForClip] ||
        ![rangeClass respondsToSelector:wrap] || ![sequence respondsToSelector:remove]) {
        return @"Timeline range deletion is unavailable";
    }
    id undoHandler = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(undoHandler));
    NSUndoManager *undo = ((id (*)(id, SEL))objc_msgSend)(undoHandler, @selector(undoManager));
    if (!undo.isUndoRegistrationEnabled) return @"The timeline is not ready for undoable editing";

    // Transcript times and these bounds are in root-item space, not display timecode.
    CMTimeRange bounds = ((CMTimeRange (*)(id, SEL))STRET_MSG)(root, @selector(clippedRange));
    CMTime frame = ((CMTime (*)(id, SEL))STRET_MSG)(timeline, frameSel);
    if (!CMTIMERANGE_IS_VALID(bounds) || !CMTIME_IS_NUMERIC(bounds.start) ||
        !CMTIME_IS_NUMERIC(CMTimeRangeGetEnd(bounds)) || !CMTIME_IS_NUMERIC(frame) || frame.value <= 0) {
        return @"Cannot read the storyline bounds or frame duration";
    }

    NSString *lastError = nil;
    NSMutableData *storage = [NSMutableData dataWithLength:requested.count * sizeof(SpliceKitTranscriptEditRange)];
    SpliceKitTranscriptEditRange *ranges = storage.mutableBytes;
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < requested.count; i++) {
        CMTimeRange range = SpliceKitTranscript_alignRange(requested[i].CMTimeRangeValue, bounds, frame, preserveSpeech);
        if (!CMTIMERANGE_IS_VALID(range) || CMTimeCompare(range.duration, frame) < 0) {
            lastError = @"A range is outside the timeline or contains no complete frame";
            continue;
        }
        ranges[count++] = (SpliceKitTranscriptEditRange){range, i};
    }
    if (count == 0) return lastError;
    qsort(ranges, count, sizeof(*ranges), SpliceKitTranscript_compareEditRanges);

    NSMutableArray *selection = [NSMutableArray array];
    NSMutableIndexSet *batchRequests = [NSMutableIndexSet indexSet];
    NSMutableArray<NSValue *> *batchRanges = appliedRanges ? [NSMutableArray array] : nil;
    __block CMTime expected = kCMTimeZero, duration = bounds.duration;
    NSString *(^commitBatch)(void) = ^NSString *{
        if (selection.count == 0) return nil;
        NSError *error = nil;
        // Operation 0 and replaceWithGap=NO match the timeline Delete command.
        // The native action owns actionBegin:/actionEnd: and transition cleanup.
        BOOL saved = ((BOOL (*)(id, SEL, id, BOOL, int, id, NSError **))objc_msgSend)(
            sequence, remove, selection, NO, 0, root, &error);
        CMTimeRange after = ((CMTimeRange (*)(id, SEL))STRET_MSG)(root, @selector(clippedRange));
        CMTime delta = CMTimeSubtract(duration, after.duration);
        duration = after.duration;
        if (CMTIME_IS_NUMERIC(delta) && delta.value > 0) *timeRemoved = CMTimeAdd(*timeRemoved, delta);
        if (!saved) return error.localizedDescription ?: @"Final Cut Pro could not commit the range deletion";
        if (!CMTIME_IS_NUMERIC(delta) || CMTimeCompare(delta, expected) != 0) {
            return @"Timeline duration changed by a different amount than planned; undo and inspect the edit";
        }
        [deletedRequests addIndexes:batchRequests];
        [appliedRanges addObjectsFromArray:batchRanges];
        [batchRequests removeAllIndexes];
        [batchRanges removeAllObjects];
        [selection removeAllObjects];
        expected = kCMTimeZero;
        return nil;
    };

    NSArray *items = ((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems));
    NSUInteger next = count, batchLeft = items.count;
    BOOL open = NO;
    @try {
        while (next > 0) {
            CMTimeRange merged;
            NSUInteger i = SpliceKitTranscript_mergeEditRanges(ranges, next, &merged);
            NSRange itemRange = SpliceKitTranscript_itemsForRange(root, items, merged, rangeForClip);
            if (itemRange.location == NSNotFound) {
                lastError = @"A range does not map continuously to the primary storyline";
                next = i;
                continue;
            }

            BOOL nearTransition = NO;
            NSUInteger first = itemRange.location, last = NSMaxRange(itemRange) - 1;
            for (NSUInteger j = first > 0 ? first - 1 : 0; j <= MIN(last + 1, items.count - 1); j++) {
                if (((BOOL (*)(id, SEL))objc_msgSend)(items[j], @selector(isTransition))) {
                    nearTransition = YES;
                    break;
                }
            }
            if (selection.count && (last >= batchLeft || nearTransition)) {
                // A native range edit can replace its clip or an adjacent transition.
                // Finish the later batch and resolve the earlier range against live items.
                NSString *error = commitBatch();
                if (error) { lastError = error; break; }
                items = ((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems));
                batchLeft = items.count;
                continue;
            }

            NSUInteger savedCount = selection.count;
            if (!SpliceKitTranscript_appendRangeSelection(root, items, itemRange, merged, rangeForClip, rangeClass, selection)) {
                [selection removeObjectsInRange:NSMakeRange(savedCount, selection.count - savedCount)];
                lastError = @"A range could not be converted to local clip coordinates";
                next = i;
                continue;
            }
            if (!open) {
                [undo beginUndoGrouping];
                open = YES;
            }
            batchLeft = first;
            expected = CMTimeAdd(expected, merged.duration);
            if (batchRanges) [batchRanges addObject:[NSValue valueWithCMTimeRange:merged]];
            for (NSUInteger j = i; j < next; j++) [batchRequests addIndex:ranges[j].request];
            next = i;
            if (nearTransition && next > 0) {
                NSString *error = commitBatch();
                if (error) { lastError = error; break; }
                items = ((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems));
                batchLeft = items.count;
            }
        }
        if (next == 0 && selection.count && batchRequests.count) {
            NSString *error = commitBatch();
            if (error) lastError = error;
        }
    } @finally {
        if (open) [undo endUndoGrouping];
    }
    if (timeRemoved->value > 0 && [timeline respondsToSelector:@selector(reloadTimelineView:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(timeline, @selector(reloadTimelineView:), nil);
    }
    return lastError;
}

static NSString *SpliceKitTranscript_moveStorylineItems(id sequence, id root, CMTimeRange source, CMTime destination) {
    SEL splitSel = @selector(operationSplitItem:atTime:forContainer:shouldBladeSplitAudio:newObjectsCreated:error:);
    SEL removeSel = @selector(removeObjectFromContainedItems:);
    SEL insertSel = @selector(insertObject:inContainedItemsAtIndex:);
    if (![sequence respondsToSelector:splitSel] || ![root respondsToSelector:removeSel] ||
        ![root respondsToSelector:insertSel]) return @"Direct storyline moves are unavailable";

    CMTime sourceEnd = CMTimeRangeGetEnd(source);
    CMTime cuts[] = {source.start, sourceEnd, destination};
    SEL itemsSel = @selector(containedItems);
    SEL rangeSel = @selector(effectiveRangeOfObject:);
    // A transition cannot be split. Remove one at a cut; others move with their clips.
    for (id item in [((id (*)(id, SEL))objc_msgSend)(root, itemsSel) copy]) {
        if (!((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(isTransition))) continue;
        CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(root, rangeSel, item);
        for (NSUInteger i = 0; i < 3; i++) {
            if (CMTimeCompare(range.start, cuts[i]) > 0 ||
                CMTimeCompare(cuts[i], CMTimeRangeGetEnd(range)) > 0) continue;
            ((BOOL (*)(id, SEL, id))objc_msgSend)(root, removeSel, item);
            break;
        }
    }
    for (NSUInteger i = 0; i < 3; i++) {
        for (id item in ((id (*)(id, SEL))objc_msgSend)(root, itemsSel)) {
            CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(root, rangeSel, item);
            if (CMTimeCompare(range.start, cuts[i]) >= 0 ||
                CMTimeCompare(cuts[i], CMTimeRangeGetEnd(range)) >= 0) continue;
            NSError *error = nil;
            if (!((BOOL (*)(id, SEL, id, CMTime, id, BOOL, id, NSError **))objc_msgSend)(
                    sequence, splitSel, item, cuts[i], root, YES, [NSMutableArray array], &error)) {
                return error.localizedDescription ?: @"Final Cut Pro could not split a storyline item";
            }
            break;
        }
    }

    NSArray *items = ((id (*)(id, SEL))objc_msgSend)(root, itemsSel);
    NSMutableArray *moved = [NSMutableArray array];
    NSUInteger itemCount = items.count, destinationIndex = itemCount;
    CMTime covered = source.start;
    for (NSUInteger i = 0; i < itemCount; i++) {
        id item = items[i];
        CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(root, rangeSel, item);
        if (destinationIndex == itemCount && CMTimeCompare(range.start, destination) >= 0) destinationIndex = i;
        if (CMTimeCompare(range.start, source.start) >= 0 && CMTimeCompare(range.start, sourceEnd) < 0) {
            CMTime end = CMTimeRangeGetEnd(range);
            if (!CMTIME_IS_NUMERIC(end) || CMTimeCompare(range.start, covered) > 0 || CMTimeCompare(end, sourceEnd) > 0) {
                return @"The source range does not map continuously to the primary storyline";
            }
            covered = CMTimeMaximum(covered, end);
            [moved addObject:item];
        }
    }
    if (CMTimeCompare(covered, sourceEnd) != 0) {
        return @"The source range does not map continuously to the primary storyline";
    }

    if (CMTimeCompare(destination, sourceEnd) > 0) destinationIndex -= moved.count;
    for (id item in moved) {
        ((BOOL (*)(id, SEL, id))objc_msgSend)(root, removeSel, item);
    }
    if ([((id (*)(id, SEL))objc_msgSend)(root, itemsSel) count] != itemCount - moved.count) {
        return @"Final Cut Pro could not remove the storyline items for the move";
    }
    for (id item in moved) {
        ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(root, insertSel, item, destinationIndex++);
    }
    return nil;
}

static NSString *SpliceKitTranscript_moveRange(id timeline, double start, double end, double destination, BOOL *moved) {
    if (!timeline) return @"No active timeline";
    SEL frameSel = @selector(sequenceFrameDuration);
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    id root = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem));
    if (!root || root != ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject)) ||
        ((BOOL (*)(id, SEL))objc_msgSend)(root, @selector(isMultiAngle))) {
        return @"Open a project’s primary storyline to move transcript ranges";
    }
    if (![timeline respondsToSelector:frameSel] || ![root respondsToSelector:@selector(effectiveRangeOfObject:)] ||
        ![root respondsToSelector:@selector(containedItems)]) return @"Timeline range moves are unavailable";

    CMTimeRange bounds = ((CMTimeRange (*)(id, SEL))STRET_MSG)(root, @selector(clippedRange));
    CMTime frame = ((CMTime (*)(id, SEL))STRET_MSG)(timeline, frameSel);
    CMTime limit = CMTimeRangeGetEnd(bounds);
    if (!CMTIMERANGE_IS_VALID(bounds) || !CMTIME_IS_NUMERIC(bounds.start) ||
        !CMTIME_IS_NUMERIC(limit) || !CMTIME_IS_NUMERIC(frame) || frame.value <= 0) {
        return @"Cannot read the storyline bounds or frame duration";
    }
    CMTimeRange source = SpliceKitTranscript_alignRange(SpliceKitTranscript_timeRange(start, end).CMTimeRangeValue,
                                                        bounds, frame, NO);
    if (!CMTIMERANGE_IS_VALID(source) || CMTimeCompare(source.duration, frame) < 0) {
        return @"The source range is outside the timeline or contains no complete frame";
    }
    CMTime target = SpliceKitTranscript_snapTime(CMTimeMakeWithSeconds(destination, 1000000000), bounds.start, frame, 0);
    if (!CMTIME_IS_NUMERIC(target)) return @"Cannot read the destination time";
    target = CMTimeMaximum(bounds.start, CMTimeMinimum(limit, target));
    if (CMTimeCompare(target, source.start) >= 0 && CMTimeCompare(target, CMTimeRangeGetEnd(source)) <= 0) return nil;

    if (timeline != SpliceKit_getActiveTimelineModule()) return @"Focus the transcript’s timeline before moving words";
    id undoHandler = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(undoHandler));
    NSUndoManager *undo = ((id (*)(id, SEL))objc_msgSend)(undoHandler, @selector(undoManager));
    if (!undo.isUndoRegistrationEnabled) return @"The timeline is not ready for undoable editing";

    NSString *error = SpliceKit_performTimelineEdit(@"Move Words",
        ^NSString *(__unused id editTimeline, id editSequence, id editRoot) {
            return SpliceKitTranscript_moveStorylineItems(editSequence, editRoot, source, target);
        });
    if (!error) {
        *moved = YES;
        if ([timeline respondsToSelector:@selector(reloadTimelineView:)]) {
            ((void (*)(id, SEL, id))objc_msgSend)(timeline, @selector(reloadTimelineView:), nil);
        }
    }
    return error;
}

static NSString *SpliceKitTranscript_applyRangeDeletion(id timeline, NSArray<NSValue *> *ranges,
        BOOL preserveSpeech, NSMutableIndexSet *deletedRequests, NSMutableArray<NSValue *> *appliedRanges,
        CMTime *timeRemoved) {
    @try {
        return SpliceKitTranscript_rippleDeleteRanges(timeline, ranges, preserveSpeech, deletedRequests,
                                                       appliedRanges, timeRemoved);
    } @catch (NSException *e) {
        return [NSString stringWithFormat:@"Exception: %@", e.reason];
    }
}

NSDictionary *SpliceKitTranscript_deleteTimelineSilenceRanges(id timeline, NSArray<NSValue *> *ranges) {
    NSMutableIndexSet *deleted = [NSMutableIndexSet indexSet];
    CMTime removed = kCMTimeZero;
    NSString *error = SpliceKitTranscript_applyRangeDeletion(timeline, ranges, YES, deleted, nil, &removed);
    NSMutableDictionary *result = [@{@"deletedCount": @(deleted.count),
                                     @"timeRemoved": @(CMTimeGetSeconds(removed))} mutableCopy];
    if (error) result[@"error"] = error;
    return result;
}

- (NSString *)applyTimelineDeletion:(NSArray<NSValue *> *)ranges
                     preserveSpeech:(BOOL)preserveSpeech
                    deletedRequests:(NSMutableIndexSet *)deletedRequests
                      appliedRanges:(NSMutableArray<NSValue *> *)appliedRanges
                        timeRemoved:(CMTime *)timeRemoved {
    return SpliceKitTranscript_applyRangeDeletion([self getActiveTimelineModule], ranges, preserveSpeech,
                                                  deletedRequests, appliedRanges, timeRemoved);
}

#pragma mark - Move Words (Drag to Reorder)

/// Moves a frame-aligned range on the primary storyline in a single undo step.
- (NSDictionary *)moveWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count toIndex:(NSUInteger)destIndex {
    if (![NSThread isMainThread]) {
        __block NSDictionary *result = nil;
        SpliceKit_executeOnMainThread(^{
            result = [self moveWordsFromIndex:startIndex count:count toIndex:destIndex];
        });
        return result ?: @{@"error": @"Timeline edit did not complete"};
    }
    [self ensurePersistedStateLoaded];
    if (self.status != SpliceKitTranscriptStatusReady) {
        return @{@"error": self.errorMessage ?: @"No ready transcript"};
    }

    @synchronized (self.mutableWords) {
        if (startIndex >= self.mutableWords.count || destIndex > self.mutableWords.count) {
            return @{@"error": @"Index out of range"};
        }
        if (count == 0) return @{@"error": @"count must be > 0"};
        count = MIN(count, self.mutableWords.count - startIndex);
        if (destIndex > startIndex && destIndex < startIndex + count) {
            return @{@"error": @"Cannot move to within source range"};
        }
    }

    SpliceKitTranscriptWord *firstWord = self.mutableWords[startIndex];
    SpliceKitTranscriptWord *lastWord = self.mutableWords[startIndex + count - 1];
    double sourceStart = firstWord.startTime;
    double sourceEnd = lastWord.endTime;

    double destTime;
    if (destIndex == 0) {
        destTime = 0;
    } else if (destIndex >= self.mutableWords.count) {
        SpliceKitTranscriptWord *lastW = self.mutableWords.lastObject;
        destTime = lastW.endTime;
    } else {
        destTime = self.mutableWords[destIndex].startTime;
    }

    SpliceKit_log(@"[Transcript] Moving words %lu-%lu (%.2fs-%.2fs) to index %lu (time %.2fs)",
                  (unsigned long)startIndex, (unsigned long)(startIndex + count - 1),
                  sourceStart, sourceEnd, (unsigned long)destIndex, destTime);

    __block NSString *error = nil;
    __block BOOL moved = NO;
    SpliceKit_executeOnMainThread(^{
        @try {
            error = SpliceKitTranscript_moveRange([self getActiveTimelineModule], sourceStart, sourceEnd, destTime, &moved);
        } @catch (NSException *e) {
            error = [NSString stringWithFormat:@"Exception: %@", e.reason];
        }
    });

    if (error) return @{@"error": error};
    NSDictionary *result = @{@"status": @"ok",
                             @"movedWords": @(moved ? count : 0),
                             @"from": @{@"start": @(sourceStart), @"end": @(sourceEnd)},
                             @"to": @(destTime)};
    if (!moved) {
        [self updateStatusUI:@"Words are already at the destination"];
        return result;
    }

    // Update data model locally: reorder words in the array
    @synchronized (self.mutableWords) {
        NSArray *movedWords = [self.mutableWords subarrayWithRange:NSMakeRange(startIndex, count)];
        [self.mutableWords removeObjectsInRange:NSMakeRange(startIndex, count)];

        NSUInteger adjustedDest = destIndex;
        if (destIndex > startIndex) {
            adjustedDest -= count;
        }
        adjustedDest = MIN(adjustedDest, self.mutableWords.count);

        NSIndexSet *insertIndices = [NSIndexSet indexSetWithIndexesInRange:
            NSMakeRange(adjustedDest, count)];
        [self.mutableWords insertObjects:movedWords atIndexes:insertIndices];

        // Re-index
        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
            self.mutableWords[i].wordIndex = i;
        }
    }

    // Resync timestamps from the actual FCP timeline state
    [self resyncTimestampsWithDeletedRanges:nil wordsDeleted:NO];
    [self rebuildTextView];
    self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
    [self updateStatusUI:[NSString stringWithFormat:@"Moved %lu words — %lu words, %lu pauses",
        (unsigned long)count, (unsigned long)self.mutableWords.count,
        (unsigned long)self.mutableSilences.count]];

    return result;
}

@end

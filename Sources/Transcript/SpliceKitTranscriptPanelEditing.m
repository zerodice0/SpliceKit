//
//  SpliceKitTranscriptPanelEditing.m
//  Maps text selections to word ranges and applies deletions and moves to the Final Cut Pro timeline.
//

#import "SpliceKitTranscriptPanelInternal.h"

@implementation SpliceKitTranscriptPanel (Editing)

#pragma mark - Delete Words (Text-Based Editing)
- (void)handleDeleteKeyInTextView {
    NSRange selectedRange = self.textView.selectedRange;
    if (selectedRange.length == 0) {
        NSBeep();
        return;
    }

    // Find all words that overlap with the selection
    NSMutableIndexSet *wordIndices = [NSMutableIndexSet indexSet];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            NSRange intersection = NSIntersectionRange(selectedRange, word.textRange);
            if (intersection.length > 0) {
                [wordIndices addIndex:word.wordIndex];
            }
        }
    }

    // Also check if any silences are fully selected (for deleting pauses)
    NSMutableArray<SpliceKitTranscriptSilence *> *selectedSilences = [NSMutableArray array];
    for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
        NSRange intersection = NSIntersectionRange(selectedRange, silence.textRange);
        if (intersection.length > 0) {
            [selectedSilences addObject:silence];
        }
    }

    if (wordIndices.count == 0 && selectedSilences.count == 0) {
        NSBeep();
        return;
    }

    // A selection containing only pause markers uses the same batch path.
    if (wordIndices.count == 0) {
        [self deleteSilences:selectedSilences];
        return;
    }

    NSUInteger startIdx = wordIndices.firstIndex;
    NSUInteger count = wordIndices.lastIndex - wordIndices.firstIndex + 1;

    SpliceKit_log(@"[Transcript] Deleting %lu words starting at index %lu",
                  (unsigned long)count, (unsigned long)startIdx);

    NSDictionary *result = [self deleteWordsFromIndex:startIdx count:count];
    SpliceKit_log(@"[Transcript] Delete result: %@", result);
}

#pragma mark - Drag & Drop Word Reordering
- (NSRange)selectedWordRange {
    NSRange sel = self.textView.selectedRange;
    if (sel.length == 0) return NSMakeRange(0, 0);

    NSMutableIndexSet *wordIndices = [NSMutableIndexSet indexSet];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            NSRange intersection = NSIntersectionRange(sel, word.textRange);
            if (intersection.length > 0) {
                [wordIndices addIndex:word.wordIndex];
            }
        }
    }

    if (wordIndices.count == 0) return NSMakeRange(0, 0);

    NSUInteger first = wordIndices.firstIndex;
    NSUInteger last = wordIndices.lastIndex;
    return NSMakeRange(first, last - first + 1);
}

- (NSUInteger)wordIndexAtCharIndex:(NSUInteger)charIdx {
    @synchronized (self.mutableWords) {
        NSUInteger i = SpliceKitTranscript_lowerBoundChar(self.mutableWords, charIdx, YES);
        if (i == self.mutableWords.count) return i;
        SpliceKitTranscriptWord *word = self.mutableWords[i];
        NSUInteger midpoint = word.textRange.location + word.textRange.length / 2;
        return word.wordIndex + (charIdx > midpoint);
    }
}

- (void)handleDropOfWordStart:(NSUInteger)srcStart count:(NSUInteger)srcCount atCharIndex:(NSUInteger)charIdx {
    NSUInteger destWordIdx = [self wordIndexAtCharIndex:charIdx];

    if (destWordIdx >= srcStart && destWordIdx <= srcStart + srcCount) {
        SpliceKit_log(@"[Transcript] Drop at same position — no-op");
        return;
    }

    SpliceKit_log(@"[Transcript] Drag-drop: words %lu-%lu -> before word %lu",
                  (unsigned long)srcStart, (unsigned long)(srcStart + srcCount - 1),
                  (unsigned long)destWordIdx);

    [self updateStatusUI:@"Moving clips on timeline..."];

    dispatch_async(dispatch_get_main_queue(), ^{
        NSDictionary *result = [self moveWordsFromIndex:srcStart count:srcCount toIndex:destWordIdx];
        if (result[@"error"]) {
            [self updateStatusUI:[NSString stringWithFormat:@"Move failed: %@", result[@"error"]]];
            SpliceKit_log(@"[Transcript] Move error: %@", result[@"error"]);
        }
    });
}

#pragma mark - Timeline Editing Operations
typedef struct {
    CMTimeRange range;
    NSUInteger request;
} SpliceKitTranscriptEditRange;

static NSValue *SpliceKitTranscript_timeRange(double start, double end) {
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

- (NSString *)refreshAfterTimelineDeletion:(NSArray<NSValue *> *)appliedRanges
                              wordsDeleted:(BOOL)wordsDeleted timeRemoved:(CMTime)timeRemoved {
    CMTime planned = kCMTimeZero;
    for (NSValue *value in appliedRanges) planned = CMTimeAdd(planned, value.CMTimeRangeValue.duration);
    NSString *error = CMTimeCompare(planned, timeRemoved) == 0
        ? [self resyncTimestampsWithDeletedRanges:appliedRanges wordsDeleted:wordsDeleted]
        : @"Timeline changed by an unexpected amount. Refresh the transcript before editing again.";
    if (error) {
        self.status = SpliceKitTranscriptStatusError;
        self.errorMessage = error;
        [self.mutableSilences removeAllObjects];
    }
    if (self.mutableWords.count == 0 || error) {
        id sequence = [self currentSequence];
        NSDictionary *state = sequence ? SpliceKit_loadSequenceState(sequence) : nil;
        if (state[@"transcript"]) {
            NSMutableDictionary *updated = [state mutableCopy];
            [updated removeObjectForKey:@"transcript"];
            SpliceKit_saveSequenceState(sequence, updated, nil);
        }
    }
    [self rebuildTextView];
    self.deleteSilencesButton.enabled = self.mutableSilences.count > 0;
    return error;
}

- (NSDictionary *)deleteWordRuns:(NSArray<NSValue *> *)wordRuns {
    if (self.status != SpliceKitTranscriptStatusReady) {
        return @{@"error": self.errorMessage ?: @"No ready transcript"};
    }
    NSMutableArray<NSValue *> *ranges = [NSMutableArray arrayWithCapacity:wordRuns.count];
    @synchronized (self.mutableWords) {
        for (NSValue *value in wordRuns) {
            NSRange words = value.rangeValue;
            double start = self.mutableWords[words.location].startTime;
            double end = self.mutableWords[NSMaxRange(words) - 1].endTime;
            [ranges addObject:SpliceKitTranscript_timeRange(start, end)];
        }
    }
    NSMutableIndexSet *deletedRequests = [NSMutableIndexSet indexSet];
    NSMutableArray<NSValue *> *appliedRanges = [NSMutableArray array];
    CMTime removed = kCMTimeZero;
    NSString *lastError = [self applyTimelineDeletion:ranges preserveSpeech:NO deletedRequests:deletedRequests
                                         appliedRanges:appliedRanges timeRemoved:&removed];
    if (deletedRequests.count == 0) {
        if (removed.value > 0) [self refreshAfterTimelineDeletion:appliedRanges wordsDeleted:YES timeRemoved:removed];
        return @{@"error": lastError ?: @"No words deleted"};
    }

    __block NSUInteger deletedWords = 0;
    @synchronized (self.mutableWords) {
        [deletedRequests enumerateIndexesWithOptions:NSEnumerationReverse usingBlock:^(NSUInteger i, BOOL *stop) {
            NSRange range = wordRuns[i].rangeValue;
            [self.mutableWords removeObjectsInRange:range];
            deletedWords += range.length;
        }];
        for (NSUInteger i = 0; i < self.mutableWords.count; i++) self.mutableWords[i].wordIndex = i;
    }
    NSString *syncError = [self refreshAfterTimelineDeletion:appliedRanges wordsDeleted:YES timeRemoved:removed];
    lastError = syncError ?: lastError;
    [self updateStatusUI:lastError ?: [NSString stringWithFormat:@"%lu words, %lu pauses",
        (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];

    if (wordRuns.count == 1) {
        CMTimeRange range = ranges.firstObject.CMTimeRangeValue;
        NSMutableDictionary *result = [@{@"status": lastError ? @"partial" : @"ok",
            @"deletedWords": @(deletedWords), @"duration": @(CMTimeGetSeconds(removed)),
            @"timeRange": @{@"start": @(CMTimeGetSeconds(range.start)),
                            @"end": @(CMTimeGetSeconds(CMTimeRangeGetEnd(range)))}} mutableCopy];
        if (lastError) result[@"lastError"] = lastError;
        return result;
    }
    if (lastError) return @{@"status": @"partial", @"deletedWords": @(deletedWords), @"lastError": lastError};
    return @{@"status": @"ok", @"deletedWords": @(deletedWords)};
}

- (NSDictionary *)deleteWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count {
    return [self performTimelineEdit:^NSDictionary *{
        [self ensurePersistedStateLoaded];
        NSUInteger total = self.mutableWords.count;
        if (startIndex >= total) return @{@"error": @"startIndex out of range"};
        if (count == 0) return @{@"error": @"count must be > 0"};
        return [self deleteWordRuns:@[[NSValue valueWithRange:NSMakeRange(startIndex, MIN(count, total - startIndex))]]];
    }];
}

- (NSDictionary *)deleteAllSilences {
    return [self deleteSilencesLongerThan:0];
}

- (NSDictionary *)deleteSilencesLongerThan:(double)minDuration {
    return [self performTimelineEdit:^NSDictionary *{
        [self ensurePersistedStateLoaded];
        NSMutableArray *selected = [NSMutableArray array];
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            if (silence.duration >= minDuration) [selected addObject:silence];
        }
        return [self deleteSilences:selected];
    }];
}

- (NSDictionary *)performTimelineEdit:(NSDictionary *(^)(void))edit {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{ result = edit(); });
    return result ?: @{@"error": @"Timeline edit did not complete"};
}

- (NSDictionary *)deleteSilences:(NSArray<SpliceKitTranscriptSilence *> *)silences {
    if (self.status != SpliceKitTranscriptStatusReady &&
        (silences.count > 0 || self.status == SpliceKitTranscriptStatusError)) {
        return @{@"status": @"partial", @"deletedCount": @0, @"totalSilences": @(silences.count), @"timeRemoved": @0,
                 @"lastError": self.errorMessage ?: @"Transcript timing is unavailable"};
    }
    if (silences.count == 0) {
        return @{@"status": @"ok", @"deletedCount": @0, @"message": @"No silences to delete"};
    }
    NSMutableArray<NSValue *> *ranges = [NSMutableArray arrayWithCapacity:silences.count];
    for (SpliceKitTranscriptSilence *silence in silences) {
        [ranges addObject:SpliceKitTranscript_timeRange(silence.startTime, silence.endTime)];
    }
    NSMutableIndexSet *deleted = [NSMutableIndexSet indexSet];
    NSMutableArray<NSValue *> *appliedRanges = [NSMutableArray array];
    CMTime removed = kCMTimeZero;
    NSString *error = [self applyTimelineDeletion:ranges preserveSpeech:YES deletedRequests:deleted
                                      appliedRanges:appliedRanges timeRemoved:&removed];
    if (deleted.count || removed.value > 0) {
        error = [self refreshAfterTimelineDeletion:appliedRanges wordsDeleted:NO timeRemoved:removed] ?: error;
    }
    [self updateStatusUI:error ?: [NSString stringWithFormat:@"%lu words, %lu pauses — removed %lu silences",
        (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count, (unsigned long)deleted.count]];

    NSMutableDictionary *response = [@{@"status": error ? @"partial" : @"ok", @"deletedCount": @(deleted.count),
        @"totalSilences": @(silences.count), @"timeRemoved": @(CMTimeGetSeconds(removed))} mutableCopy];
    if (error) response[@"lastError"] = error;
    return response;
}

#pragma mark - Move Words (Drag to Reorder)

/// Moves a frame-aligned range on the primary storyline in a single undo step.
- (NSDictionary *)moveWordsFromIndex:(NSUInteger)startIndex count:(NSUInteger)count toIndex:(NSUInteger)destIndex {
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

- (void)scheduleRetranscribe {
    SpliceKit_log(@"[Transcript] Scheduling re-transcribe after edit...");
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateStatusUI:@"Refreshing transcript..."];
        self.spinner.hidden = NO;
        [self.spinner startAnimation:nil];
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self performTimelineTranscription];
    });
}

@end

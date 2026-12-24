//
//  SpliceKitTranscriptPanelEditing.m
//  Handles transcript text gestures, deletes words and silences, and refreshes the transcript after edits.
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

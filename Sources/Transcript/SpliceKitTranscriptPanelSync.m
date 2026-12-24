//
//  SpliceKitTranscriptPanelSync.m
//  Resynchronizes word timestamps after timeline edits and tracks and changes the Final Cut Pro playhead.
//

#import "SpliceKitTranscriptPanelInternal.h"

double CMTimeToSeconds(SpliceKitTranscript_CMTime t) {
    return (t.timescale > 0) ? (double)t.value / t.timescale : 0;
}

static NSUInteger SpliceKitTranscript_wordIndexAtTime(NSArray<SpliceKitTranscriptWord *> *words,
                                                       double time, BOOL searchable) {
    if (searchable) {
        // Find the first word whose end is after time, including overlapping words.
        NSUInteger lo = 0, hi = words.count;
        while (lo < hi) {
            NSUInteger mid = lo + (hi - lo) / 2;
            if (words[mid].endTime <= time) lo = mid + 1;
            else hi = mid;
        }
        if (lo < words.count && words[lo].startTime <= time && time < words[lo].endTime) return lo;
    } else {
        // Nested timings can have out-of-order ends even with sorted starts.
        for (NSUInteger i = 0; i < words.count; i++) {
            SpliceKitTranscriptWord *word = words[i];
            if (word.startTime <= time && time < word.endTime) return i;
        }
    }
    return NSNotFound;
}

@implementation SpliceKitTranscriptPanel (Sync)

#pragma mark - Resync Timestamps from Timeline
//
// After any edit (move, delete), the word timestamps in our data model may not
// match FCP's actual timeline anymore. This method re-reads the real clip positions
// from FCP and re-maps each word using its immutable sourceMediaTime (position in
// the original source file). This is the most reliable way to stay in sync —
// trying to track cumulative shifts manually is fragile with compound edits.
//
typedef struct {
    double trim, end, timelineStart, furthest;
    NSUInteger order;
} SpliceKitTranscriptSourceRange;

typedef NSDictionary<NSString *, NSMutableData *> SpliceKitTranscriptSourceIndex;

static int SpliceKitTranscript_compareSourceRanges(const void *a, const void *b) {
    double left = ((const SpliceKitTranscriptSourceRange *)a)->trim;
    double right = ((const SpliceKitTranscriptSourceRange *)b)->trim;
    return (left > right) - (left < right);
}

// The middle row is the root of each sorted slice. Cache the subtree's maximum end
// so a long overlapping clip does not force a scan of the short clips beside it.
static double SpliceKitTranscript_indexSourceEnds(SpliceKitTranscriptSourceRange *rows, NSUInteger lo, NSUInteger hi) {
    if (lo == hi) return -INFINITY;
    NSUInteger mid = lo + (hi - lo) / 2;
    double left = SpliceKitTranscript_indexSourceEnds(rows, lo, mid);
    double right = SpliceKitTranscript_indexSourceEnds(rows, mid + 1, hi);
    return rows[mid].furthest = MAX(rows[mid].end, MAX(left, right));
}

static SpliceKitTranscriptSourceIndex *SpliceKitTranscript_indexSources(NSArray<NSDictionary *> *clips) {
    NSMutableDictionary<NSString *, NSMutableData *> *index = [NSMutableDictionary dictionary];
    NSMutableData *all = [NSMutableData data];
    index[@""] = all; // A missing path on a word matches clips from any source.
    NSUInteger order = 0;
    for (NSDictionary *clip in clips) {
        NSURL *url = clip[@"mediaURL"];
        if (!url) continue;
        NSString *path = url.path;
        double trim = [clip[@"trimStart"] doubleValue];
        SpliceKitTranscriptSourceRange row = {
            trim, trim + [clip[@"duration"] doubleValue], [clip[@"timelineStart"] doubleValue], 0, order++
        };
        [all appendBytes:&row length:sizeof(row)];
        if (path.length) {
            NSMutableData *data = index[path];
            if (!data) index[path] = data = [NSMutableData data];
            [data appendBytes:&row length:sizeof(row)];
        }
    }
    [index enumerateKeysAndObjectsUsingBlock:^(NSString *path, NSMutableData *data, BOOL *stop) {
        NSUInteger count = data.length / sizeof(SpliceKitTranscriptSourceRange);
        if (!count) return;
        SpliceKitTranscriptSourceRange *rows = data.mutableBytes;
        qsort(rows, count, sizeof(*rows), SpliceKitTranscript_compareSourceRanges);
        SpliceKitTranscript_indexSourceEnds(rows, 0, count);
    }];
    return index;
}

typedef struct {
    double time, trimTolerance, endTolerance, headroom;
} SpliceKitTranscriptSourceQuery;

typedef void (^SpliceKitTranscriptSourceVisit)(const SpliceKitTranscriptSourceRange *);

static void SpliceKitTranscript_visitSourceRanges(const SpliceKitTranscriptSourceRange *rows, NSUInteger lo,
        NSUInteger hi, SpliceKitTranscriptSourceQuery query, SpliceKitTranscriptSourceVisit visit) {
    if (lo == hi) return;
    NSUInteger mid = lo + (hi - lo) / 2;
    const SpliceKitTranscriptSourceRange *row = &rows[mid];
    if (row->furthest + query.endTolerance <= query.time) return;

    SpliceKitTranscript_visitSourceRanges(rows, lo, mid, query, visit);
    if (query.time < row->trim - query.trimTolerance && row->trim - query.time > query.headroom) return;
    if (query.time < row->end + query.endTolerance) visit(row);
    SpliceKitTranscript_visitSourceRanges(rows, mid + 1, hi, query, visit);
}

static const double SpliceKitTranscript_sourceTolerance = 0.000001;

static void SpliceKitTranscript_resyncMovedWord(SpliceKitTranscriptWord *word, NSData *source) {
    const double fuzzy = 0.01, exact = SpliceKitTranscript_sourceTolerance;
    double time = word.sourceMediaTime;
    __block const SpliceKitTranscriptSourceRange *match = NULL, *fallback = NULL;
    SpliceKitTranscript_visitSourceRanges(source.bytes, 0, source.length / sizeof(SpliceKitTranscriptSourceRange),
        (SpliceKitTranscriptSourceQuery){time, fuzzy, fuzzy, 0}, ^(const SpliceKitTranscriptSourceRange *row) {
            if (time >= row->trim - exact && time < row->end - exact) {
                if (!match || row->order < match->order) match = row;
            } else if (!fallback || row->order < fallback->order) {
                fallback = row;
            }
        });
    if (!match) match = fallback;
    if (match) {
        word.startTime = match->timelineStart + (time - match->trim);
        word.clipTimelineStart = match->timelineStart;
        word.sourceMediaOffset = match->trim;
    }
}

typedef struct {
    double start, duration, clipStart, trimStart;
} SpliceKitTranscriptWordPlacement;

static BOOL SpliceKitTranscript_placeWord(SpliceKitTranscriptWord *word, NSData *source,
                                          double expectedTime, double frame, BOOL canTrimHead,
                                          SpliceKitTranscriptWordPlacement *placement) {
    const double tolerance = SpliceKitTranscript_sourceTolerance;
    double sourceStart = word.sourceMediaTime;
    // A previous edit may have already clipped the word's head, without changing its original anchor.
    if (fabs(word.startTime - word.clipTimelineStart) <= tolerance) {
        sourceStart = MAX(sourceStart, word.sourceMediaOffset);
    }
    double sourceEnd = sourceStart + word.duration;
    canTrimHead = canTrimHead && word.sourceMediaPath.length;
    double headroom = canTrimHead ? frame + tolerance : 0;
    __block double best = INFINITY, bestFollowing = INFINITY;
    __block NSUInteger bestOrder = NSNotFound, followingOrder = NSNotFound;
    __block SpliceKitTranscriptWordPlacement following = {0};
    SpliceKitTranscript_visitSourceRanges(source.bytes, 0, source.length / sizeof(SpliceKitTranscriptSourceRange),
        (SpliceKitTranscriptSourceQuery){sourceStart, tolerance, 0, headroom}, ^(const SpliceKitTranscriptSourceRange *row) {
            double trim = row->trim, end = row->end, clipStart = row->timelineStart;
            double start = clipStart + MAX(0, sourceStart - trim);
            double distance = fabs(start - expectedTime);
            if (sourceStart >= trim - tolerance) {
                // The original scan returned the first in-tolerance match immediately.
                BOOL better = distance <= tolerance && best <= tolerance ? row->order < bestOrder
                    : distance < best || (distance == best && row->order < bestOrder);
                if (!better) return;
                *placement = (SpliceKitTranscriptWordPlacement){
                    start, MAX(0, MIN(end, sourceEnd) - MAX(sourceStart, trim)), clipStart, trim
                };
                best = distance;
                bestOrder = row->order;
            } else if (canTrimHead && trim < sourceEnd && trim - sourceStart <= headroom && distance <= headroom &&
                       (distance < bestFollowing || (distance == bestFollowing && row->order < followingOrder))) {
                following = (SpliceKitTranscriptWordPlacement){clipStart, MIN(end, sourceEnd) - trim, clipStart, trim};
                bestFollowing = distance;
                followingOrder = row->order;
            }
        });
    if (best > tolerance && bestFollowing < best) *placement = following;
    return isfinite(best) || isfinite(bestFollowing);
}

static BOOL SpliceKitTranscript_resyncAfterDeletion(NSArray<SpliceKitTranscriptWord *> *words,
                                                    SpliceKitTranscriptSourceIndex *sources,
                                                    NSArray<NSValue *> *deletedRanges,
                                                    double frame, BOOL wordsDeleted) {
    if (words.count == 0) return YES;
    // Keep the old positions and order intact if even one remaining word cannot be resolved.
    NSMutableData *storage = [NSMutableData dataWithLength:words.count * sizeof(SpliceKitTranscriptWordPlacement)];
    SpliceKitTranscriptWordPlacement *placements = storage.mutableBytes;
    NSUInteger remaining = deletedRanges.count;
    double shift = 0;
    for (NSUInteger i = 0; i < words.count; i++) {
        SpliceKitTranscriptWord *word = words[i];
        double oldStart = word.startTime;
        if (i > 0 && oldStart < words[i - 1].startTime) return NO;
        double insideCut = 0;
        BOOL containsStart = NO;
        // Native batches record disjoint ranges from right to left; words are already time ordered.
        while (remaining > 0) {
            CMTimeRange range = deletedRanges[remaining - 1].CMTimeRangeValue;
            double start = CMTimeGetSeconds(range.start);
            double end = CMTimeGetSeconds(CMTimeRangeGetEnd(range));
            if (oldStart < end) {
                containsStart = oldStart >= start;
                if (containsStart) insideCut = oldStart - start;
                break;
            }
            shift += CMTimeGetSeconds(range.duration);
            remaining--;
        }
        if (!SpliceKitTranscript_placeWord(word, sources[word.sourceMediaPath ?: @""], oldStart - shift - insideCut, frame,
                                          wordsDeleted && containsStart, &placements[i])) return NO;
    }
    for (NSUInteger i = 0; i < words.count; i++) {
        SpliceKitTranscriptWord *word = words[i];
        SpliceKitTranscriptWordPlacement p = placements[i];
        word.startTime = p.start;
        word.duration = p.duration;
        word.clipTimelineStart = p.clipStart;
        word.sourceMediaOffset = p.trimStart;
    }
    return YES;
}

- (NSString *)resyncTimestampsWithDeletedRanges:(NSArray<NSValue *> *)deletedRanges wordsDeleted:(BOOL)wordsDeleted {
    if (self.mutableWords.count == 0) {
        [self.mutableSilences removeAllObjects];
        return nil;
    }
    BOOL isDeletion = deletedRanges != nil;
    SpliceKit_log(@"[Transcript] Resyncing timestamps from timeline...");

    __block NSArray *clipInfos = nil;
    __block double frame = 0;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = [self getActiveTimelineModule];
            if (!timeline) return;
            if (wordsDeleted) {
                CMTime duration = ((CMTime (*)(id, SEL))STRET_MSG)(timeline, @selector(sequenceFrameDuration));
                frame = CMTimeGetSeconds(duration);
            }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) return;

            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                : nil;
            clipInfos = [self collectClipInfosForSequence:sequence primaryObject:primaryObj errorMessage:nil];
        } @catch (NSException *e) {
            SpliceKit_log(@"[Transcript] Resync error: %@", e.reason);
        }
    });

    if (!isDeletion && clipInfos.count == 0) return nil;

    SpliceKitTranscriptSourceIndex *sources = SpliceKitTranscript_indexSources(clipInfos);
    SpliceKit_log(@"[Transcript] Resync: found %lu clips on timeline",
        (unsigned long)(sources[@""].length / sizeof(SpliceKitTranscriptSourceRange)));

    @synchronized (self.mutableWords) {
        if (isDeletion) {
            if (!SpliceKitTranscript_resyncAfterDeletion(self.mutableWords, sources, deletedRanges, frame, wordsDeleted)) {
                return @"Some remaining words could not be matched to the timeline. Refresh the transcript before editing again.";
            }
        } else {
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                SpliceKitTranscript_resyncMovedWord(word, sources[word.sourceMediaPath ?: @""]);
            }
        }

        for (NSUInteger i = 1; i < self.mutableWords.count; i++) {
            if (self.mutableWords[i - 1].startTime <= self.mutableWords[i].startTime) continue;
            [self.mutableWords sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
                if (a.startTime < b.startTime) return NSOrderedAscending;
                if (a.startTime > b.startTime) return NSOrderedDescending;
                return NSOrderedSame;
            }];
            for (NSUInteger j = 0; j < self.mutableWords.count; j++) self.mutableWords[j].wordIndex = j;
            break;
        }

    }

    [self detectSilences];
    SpliceKit_log(@"[Transcript] Resync complete");
    return nil;
}

#pragma mark - Playhead Sync
// A 100ms timer that reads FCP's current playhead position and highlights the
// corresponding word in the transcript. Uses three different selector fallbacks
// (currentSequenceTime, playheadTime, playheadSequenceTime) because different
// FCP versions expose the playhead through different methods.
// We only update the highlight when the word changes (not every tick) and
// only clear/set the single affected range to avoid flickering the whole document.
- (void)startPlayheadTimer {
    [self stopPlayheadTimer];
    self.playheadTimer = [NSTimer scheduledTimerWithTimeInterval:0.1
                                                         target:self
                                                       selector:@selector(playheadTimerFired:)
                                                       userInfo:nil
                                                        repeats:YES];
}

- (void)stopPlayheadTimer {
    [self.playheadTimer invalidate];
    self.playheadTimer = nil;
}

- (void)playheadTimerFired:(NSTimer *)timer {
    if (self.status != SpliceKitTranscriptStatusReady) return;
    if (self.mutableWords.count == 0) return;
    if (!self.panel.isVisible) return;

    __block double playheadTime = -1;
    @try {
        id timeline = [self getActiveTimelineModule];
        if (!timeline) return;

        SEL currentTimeSel = NSSelectorFromString(@"currentSequenceTime");
        if ([timeline respondsToSelector:currentTimeSel]) {
            SpliceKitTranscript_CMTime t = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                timeline, currentTimeSel);
            double secs = CMTimeToSeconds(t);
            if (secs >= 0) playheadTime = secs;
        }

        if (playheadTime < 0 && [timeline respondsToSelector:@selector(playheadTime)]) {
            SpliceKitTranscript_CMTime t = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                timeline, @selector(playheadTime));
            playheadTime = CMTimeToSeconds(t);
        }

        if (playheadTime < 0) {
            id container = [self getEditorContainer];
            SEL pstSel = NSSelectorFromString(@"playheadSequenceTime");
            if (container && [container respondsToSelector:pstSel]) {
                SpliceKitTranscript_CMTime t = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                    container, pstSel);
                playheadTime = CMTimeToSeconds(t);
            }
        }
    } @catch (NSException *e) {}

    if (playheadTime >= 0) {
        [self updatePlayheadHighlight:playheadTime];
    }
}

- (void)updatePlayheadHighlight:(double)timeInSeconds {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.suppressTextViewCallbacks) return;
        if (self.searchResultRanges.count > 0) return;

        NSTextStorage *storage = self.textView.textStorage;
        NSUInteger storageLen = storage.length;
        if (storageLen == 0) return;

        // Find which word the playhead is on
        NSRange newRange = NSMakeRange(NSNotFound, 0);
        @synchronized (self.mutableWords) {
            NSUInteger i = SpliceKitTranscript_wordIndexAtTime(self.mutableWords, timeInSeconds, self.wordTimesSearchable);
            if (i != NSNotFound) {
                NSRange range = self.mutableWords[i].textRange;
                if (NSMaxRange(range) <= storageLen) newRange = range;
            }
        }

        // Skip update if same word is already highlighted
        if (NSEqualRanges(newRange, self.lastPlayheadHighlightRange)) return;

        self.suppressTextViewCallbacks = YES;

        // Clear only the previous highlight (not the whole document)
        if (self.lastPlayheadHighlightRange.location != NSNotFound &&
            self.lastPlayheadHighlightRange.location + self.lastPlayheadHighlightRange.length <= storageLen) {
            [storage removeAttribute:NSBackgroundColorAttributeName
                               range:self.lastPlayheadHighlightRange];
        }

        // Apply new highlight
        if (newRange.location != NSNotFound) {
            [storage addAttribute:NSBackgroundColorAttributeName
                            value:[NSColor colorWithCalibratedRed:0.2 green:0.5 blue:1.0 alpha:0.3]
                            range:newRange];
        }

        self.lastPlayheadHighlightRange = newRange;
        self.suppressTextViewCallbacks = NO;
    });
}

- (void)highlightWordRange:(NSRange)wordRange color:(NSColor *)color {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.mutableWords.count == 0) return;
        self.suppressTextViewCallbacks = YES;

        NSTextStorage *storage = self.textView.textStorage;
        NSUInteger end = MIN(wordRange.location + wordRange.length, self.mutableWords.count);

        for (NSUInteger i = wordRange.location; i < end; i++) {
            SpliceKitTranscriptWord *word = self.mutableWords[i];
            if (word.textRange.location + word.textRange.length <= storage.length) {
                [storage addAttribute:NSBackgroundColorAttributeName
                                value:color
                                range:word.textRange];
            }
        }

        self.suppressTextViewCallbacks = NO;

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            self.suppressTextViewCallbacks = YES;
            [storage removeAttribute:NSBackgroundColorAttributeName
                               range:NSMakeRange(0, storage.length)];
            self.suppressTextViewCallbacks = NO;
        });
    });
}

#pragma mark - FCP Integration Helpers
// These reach into FCP's runtime to get the active timeline module and move the
// playhead. The chain is: NSApp -> delegate -> activeEditorContainer -> timelineModule.
- (id)getEditorContainer {
    id app = ((id (*)(id, SEL))objc_msgSend)(
        objc_getClass("NSApplication"), @selector(sharedApplication));
    id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
    if (!delegate) return nil;

    SEL aecSel = @selector(activeEditorContainer);
    if (![delegate respondsToSelector:aecSel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(delegate, aecSel);
}

- (id)getActiveTimelineModule {
    id container = [self getEditorContainer];
    if (!container) return nil;

    SEL tmSel = NSSelectorFromString(@"timelineModule");
    if ([container respondsToSelector:tmSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(container, tmSel);
    }
    return nil;
}

/// Moves the playhead to an exact time (in seconds) by constructing a CMTime and
/// calling setPlayheadTime: on the timeline module. The timescale is read from
/// the sequence's frame duration so we snap to exact frame boundaries.
- (void)setPlayheadToTime:(double)seconds {
    id timeline = [self getActiveTimelineModule];
    if (!timeline) return;

    int32_t timescale = 600;
    if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
        SpliceKitTranscript_CMTime fd = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
            timeline, @selector(sequenceFrameDuration));
        if (fd.timescale > 0) timescale = fd.timescale;
    }

    SpliceKitTranscript_CMTime cmTime = {
        .value = (int64_t)(seconds * timescale),
        .timescale = timescale,
        .flags = 1,
        .epoch = 0
    };

    SEL setPlayheadSel = NSSelectorFromString(@"setPlayheadTime:");
    if ([timeline respondsToSelector:setPlayheadSel]) {
        ((void (*)(id, SEL, SpliceKitTranscript_CMTime))objc_msgSend)(timeline, setPlayheadSel, cmTime);
    }
}

@end

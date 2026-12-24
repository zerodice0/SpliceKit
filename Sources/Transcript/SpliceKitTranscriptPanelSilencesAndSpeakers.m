//
//  SpliceKitTranscriptPanelSilencesAndSpeakers.m
//  Finds pauses between words, assigns speakers, and resolves source media URLs from Final Cut Pro clips.
//

#import "SpliceKitTranscriptPanelInternal.h"

@implementation SpliceKitTranscriptPanel (SilencesAndSpeakers)

#pragma mark - Silence Detection
- (void)detectSilences {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self detectSilences]; });
        return;
    }
    if (self.mutableWords.count < 2) {
        [self.mutableSilences removeAllObjects];
        return;
    }

    NSMutableArray<SpliceKitTranscriptSilence *> *silences = [NSMutableArray array];
    @synchronized (self.mutableWords) {

        // Compute median word duration to detect silence absorption.
        // Some engines (especially Parakeet) extend a word's endTime through trailing
        // silence instead of leaving a gap, making pauses invisible to gap-only detection.
        NSMutableArray<NSNumber *> *durations = [NSMutableArray arrayWithCapacity:self.mutableWords.count];
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            [durations addObject:@(word.duration)];
        }
        [durations sortUsingSelector:@selector(compare:)];
        double medianDuration = [durations[durations.count / 2] doubleValue];
        // Use 75th percentile as a more robust estimate of "normal" word length
        double p75Duration = [durations[(NSUInteger)(durations.count * 0.75)] doubleValue];

        // Words longer than 2x the 75th percentile are suspicious — likely contain
        // absorbed silence. Previous threshold of MAX(3x median, 1.0) was too aggressive
        // and missed pauses absorbed into 0.5-0.9s words.
        double suspectThreshold = MAX(p75Duration * 2.0, self.silenceThreshold * 2.0);

        // Phase 1: Also compute start-to-start intervals to detect silence in engines
        // that produce contiguous timestamps (endTime[i] == startTime[i+1]) with no gaps.
        // A large start-to-start interval relative to typical speech rate implies a pause.
        NSMutableArray<NSNumber *> *intervals = [NSMutableArray arrayWithCapacity:self.mutableWords.count - 1];
        for (NSUInteger i = 0; i < self.mutableWords.count - 1; i++) {
            double interval = self.mutableWords[i + 1].startTime - self.mutableWords[i].startTime;
            if (interval > 0) [intervals addObject:@(interval)];
        }
        [intervals sortUsingSelector:@selector(compare:)];
        double medianInterval = intervals.count > 0 ? [intervals[intervals.count / 2] doubleValue] : 0;

        for (NSUInteger i = 0; i < self.mutableWords.count - 1; i++) {
            SpliceKitTranscriptWord *current = self.mutableWords[i];
            SpliceKitTranscriptWord *next = self.mutableWords[i + 1];
            BOOL silenceAdded = NO;

            // Standard inter-word gap detection
            double gap = next.startTime - current.endTime;
            if (gap >= self.silenceThreshold) {
                SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                silence.startTime = current.endTime;
                silence.endTime = next.startTime;
                silence.duration = gap;
                silence.afterWordIndex = i;
                [silences addObject:silence];
                silenceAdded = YES;
            }

            // Intra-word silence detection: if a word is suspiciously long, the tail
            // portion beyond a typical word duration is likely absorbed silence.
            if (!silenceAdded && current.duration >= suspectThreshold) {
                double estimatedSpeechEnd = current.startTime + medianDuration;
                double intraGap = current.endTime - estimatedSpeechEnd;
                if (intraGap >= self.silenceThreshold) {
                    SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                    silence.startTime = estimatedSpeechEnd;
                    silence.endTime = current.endTime;
                    silence.duration = intraGap;
                    silence.afterWordIndex = i;
                    [silences addObject:silence];
                    silenceAdded = YES;
                }
            }

            // Phase 2: Start-to-start interval detection for contiguous-timestamp engines.
            // If gap was 0 (no inter-word gap) and no intra-word silence was found,
            // check if the interval between word starts is abnormally long.
            if (!silenceAdded && medianInterval > 0) {
                double interval = next.startTime - current.startTime;
                // An interval > 2.5x median with duration >= threshold indicates a pause
                // absorbed into contiguous timing
                if (interval > medianInterval * 2.5 && interval - medianDuration >= self.silenceThreshold) {
                    double silenceStart = current.startTime + medianDuration;
                    double silenceDuration = next.startTime - silenceStart;
                    if (silenceDuration >= self.silenceThreshold) {
                        SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                        silence.startTime = silenceStart;
                        silence.endTime = next.startTime;
                        silence.duration = silenceDuration;
                        silence.afterWordIndex = i;
                        [silences addObject:silence];
                    }
                }
            }
        }

        // Check last word too
        SpliceKitTranscriptWord *lastWord = self.mutableWords.lastObject;
        if (lastWord.duration >= suspectThreshold) {
            double estimatedSpeechEnd = lastWord.startTime + medianDuration;
            double intraGap = lastWord.endTime - estimatedSpeechEnd;
            if (intraGap >= self.silenceThreshold) {
                SpliceKitTranscriptSilence *silence = [[SpliceKitTranscriptSilence alloc] init];
                silence.startTime = estimatedSpeechEnd;
                silence.endTime = lastWord.endTime;
                silence.duration = intraGap;
                silence.afterWordIndex = self.mutableWords.count - 1;
                [silences addObject:silence];
            }
        }

        // Sort by start time since intra-word silences may interleave with gap silences
        [silences sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptSilence *a, SpliceKitTranscriptSilence *b) {
            if (a.startTime < b.startTime) return NSOrderedAscending;
            if (a.startTime > b.startTime) return NSOrderedDescending;
            return NSOrderedSame;
        }];
    }
    self.mutableSilences = silences;

    SpliceKit_log(@"[Transcript] Detected %lu silences (threshold: %.2fs, suspectThreshold: %.2fs)",
                  (unsigned long)silences.count, self.silenceThreshold,
                  self.silenceThreshold * 2.0);
}

- (NSUInteger)redetectSilencesAndRefreshUI {
    if (![NSThread isMainThread]) {
        __block NSUInteger count = 0;
        SpliceKit_executeOnMainThread(^{ count = [self redetectSilencesAndRefreshUI]; });
        return count;
    }
    if (self.status != SpliceKitTranscriptStatusReady) return self.mutableSilences.count;
    [self detectSilences];
    [self rebuildTextView];
    NSUInteger count = self.mutableSilences.count;
    self.deleteSilencesButton.enabled = count > 0;
    [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses",
        (unsigned long)self.mutableWords.count, (unsigned long)count]];
    return count;
}

#pragma mark - Speaker Assignment
- (void)assignSpeakers {
    // If speaker diarization provided real labels, keep them.
    // Fill gaps: short runs of "Unknown" between the same speaker inherit that speaker.
    // This is standard diarization cleanup — the diarizer often drops confidence on
    // 1-2 word fragments at sentence boundaries, creating noise in the display.
    // Users can always manually override via setSpeaker:forWordsFrom:count:.
    @synchronized (self.mutableWords) {
        NSUInteger count = self.mutableWords.count;
        if (count == 0) return;

        // Pass 1: fill empty/nil speakers with "Unknown"
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            if (!word.speaker || word.speaker.length == 0) {
                word.speaker = @"Unknown";
            }
        }

        // Pass 2: propagate known speakers to neighboring "Unknown" runs.
        // For each run of Unknown words, if the speakers before and after the run
        // are the same, assign that speaker to the entire run. If only one side
        // has a known speaker, use that. This merges fragments like:
        //   Speaker 1 | Unknown | Speaker 1  →  Speaker 1 | Speaker 1 | Speaker 1
        NSUInteger i = 0;
        while (i < count) {
            if ([self.mutableWords[i].speaker isEqualToString:@"Unknown"]) {
                // Find the end of this Unknown run
                NSUInteger runStart = i;
                while (i < count && [self.mutableWords[i].speaker isEqualToString:@"Unknown"]) {
                    i++;
                }
                NSUInteger runEnd = i; // exclusive
                NSUInteger runLen = runEnd - runStart;

                // Get speakers before and after the run
                NSString *before = (runStart > 0) ? self.mutableWords[runStart - 1].speaker : nil;
                NSString *after = (runEnd < count) ? self.mutableWords[runEnd].speaker : nil;
                BOOL beforeKnown = before && ![before isEqualToString:@"Unknown"];
                BOOL afterKnown = after && ![after isEqualToString:@"Unknown"];

                NSString *assign = nil;
                if (beforeKnown && afterKnown && [before isEqualToString:after]) {
                    // Same speaker on both sides — merge
                    assign = before;
                } else if (runLen <= 3) {
                    // Short run (1-3 words) — assign from whichever side is known
                    if (beforeKnown) assign = before;
                    else if (afterKnown) assign = after;
                }

                if (assign) {
                    for (NSUInteger j = runStart; j < runEnd; j++) {
                        self.mutableWords[j].speaker = assign;
                    }
                }
            } else {
                i++;
            }
        }
    }
}

- (void)setSpeaker:(NSString *)speaker forWordsFrom:(NSUInteger)startIndex count:(NSUInteger)count {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self setSpeaker:speaker forWordsFrom:startIndex count:count]; });
        return;
    }
    [self ensurePersistedStateLoaded];

    @synchronized (self.mutableWords) {
        NSUInteger total = self.mutableWords.count;
        if (startIndex >= total || count == 0) return;
        NSUInteger end = startIndex + MIN(count, total - startIndex);
        for (NSUInteger i = startIndex; i < end; i++) {
            self.mutableWords[i].speaker = speaker;
        }
    }
    [self rebuildTextView];
}

#pragma mark - Media URL Discovery
- (NSURL *)getMediaURLForClip:(id)clip {
    // Chain 1: clip.media.originalMediaURL
    @try {
        if ([clip respondsToSelector:NSSelectorFromString(@"media")]) {
            id media = ((id (*)(id, SEL))objc_msgSend)(clip, NSSelectorFromString(@"media"));
            if (media) {
                SEL omSel = NSSelectorFromString(@"originalMediaURL");
                if ([media respondsToSelector:omSel]) {
                    id url = ((id (*)(id, SEL))objc_msgSend)(media, omSel);
                    if (url && [url isKindOfClass:[NSURL class]]) return url;
                }

                SEL omrSel = NSSelectorFromString(@"originalMediaRep");
                if ([media respondsToSelector:omrSel]) {
                    id rep = ((id (*)(id, SEL))objc_msgSend)(media, omrSel);
                    if (rep) {
                        SEL fuSel = NSSelectorFromString(@"fileURLs");
                        if ([rep respondsToSelector:fuSel]) {
                            id urls = ((id (*)(id, SEL))objc_msgSend)(rep, fuSel);
                            if ([urls isKindOfClass:[NSArray class]] && [(NSArray *)urls count] > 0) {
                                id url = [(NSArray *)urls firstObject];
                                if ([url isKindOfClass:[NSURL class]]) return url;
                            }
                        }
                        SEL urlSel = NSSelectorFromString(@"URL");
                        if ([rep respondsToSelector:urlSel]) {
                            id url = ((id (*)(id, SEL))objc_msgSend)(rep, urlSel);
                            if ([url isKindOfClass:[NSURL class]]) return url;
                        }
                    }
                }

                SEL crSel = NSSelectorFromString(@"currentRep");
                if ([media respondsToSelector:crSel]) {
                    id rep = ((id (*)(id, SEL))objc_msgSend)(media, crSel);
                    if (rep) {
                        SEL fuSel = NSSelectorFromString(@"fileURLs");
                        if ([rep respondsToSelector:fuSel]) {
                            id urls = ((id (*)(id, SEL))objc_msgSend)(rep, fuSel);
                            if ([urls isKindOfClass:[NSArray class]] && [(NSArray *)urls count] > 0) {
                                id url = [(NSArray *)urls firstObject];
                                if ([url isKindOfClass:[NSURL class]]) return url;
                            }
                        }
                    }
                }
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] Exception getting media URL (chain 1): %@", e.reason);
    }

    // Chain 1b: FFAnchoredClip -> clipRef (FFClipRef) -> assets -> FFAsset -> originalMediaURL
    // FFAnchoredClip is a media reference, not a container. Its .media returns FFClipRef
    // which doesn't have file URLs directly, but its .assets set contains FFAsset objects.
    @try {
        SEL clipRefSel = NSSelectorFromString(@"clipRef");
        if ([clip respondsToSelector:clipRefSel]) {
            id clipRef = ((id (*)(id, SEL))objc_msgSend)(clip, clipRefSel);
            if (clipRef) {
                SEL assetsSel = NSSelectorFromString(@"assets");
                if ([clipRef respondsToSelector:assetsSel]) {
                    id assets = ((id (*)(id, SEL))objc_msgSend)(clipRef, assetsSel);
                    NSArray *assetArray = nil;
                    if ([assets isKindOfClass:[NSSet class]]) assetArray = [(NSSet *)assets allObjects];
                    else if ([assets isKindOfClass:[NSArray class]]) assetArray = assets;
                    for (id asset in assetArray) {
                        SEL omSel = NSSelectorFromString(@"originalMediaURL");
                        if ([asset respondsToSelector:omSel]) {
                            id url = ((id (*)(id, SEL))objc_msgSend)(asset, omSel);
                            if ([url isKindOfClass:[NSURL class]]) return url;
                        }
                    }
                }
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] Exception getting media URL (chain 1b clipRef): %@", e.reason);
    }

    // Chain 2: clip.assetMediaReference -> resolvedURL
    @try {
        SEL amrSel = NSSelectorFromString(@"assetMediaReference");
        if ([clip respondsToSelector:amrSel]) {
            id ref = ((id (*)(id, SEL))objc_msgSend)(clip, amrSel);
            if (ref) {
                SEL ruSel = NSSelectorFromString(@"resolvedURL");
                if ([ref respondsToSelector:ruSel]) {
                    id url = ((id (*)(id, SEL))objc_msgSend)(ref, ruSel);
                    if ([url isKindOfClass:[NSURL class]]) return url;
                }
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Transcript] Exception getting media URL (chain 2): %@", e.reason);
    }

    // Chain 3: KVC path clip.media.fileURL
    @try {
        id url = [clip valueForKeyPath:@"media.fileURL"];
        if ([url isKindOfClass:[NSURL class]]) return url;
    } @catch (NSException *e) {}

    // Chain 4: KVC path clip.clipInPlace.asset.originalMediaURL
    @try {
        id url = [clip valueForKeyPath:@"clipInPlace.asset.originalMediaURL"];
        if ([url isKindOfClass:[NSURL class]]) return url;
    } @catch (NSException *e) {}

    // Chain 5: iterate properties looking for NSURL
    @try {
        if ([clip respondsToSelector:NSSelectorFromString(@"media")]) {
            id media = ((id (*)(id, SEL))objc_msgSend)(clip, NSSelectorFromString(@"media"));
            if (media) {
                unsigned int propCount = 0;
                Class cls = [media class];
                while (cls && cls != [NSObject class]) {
                    objc_property_t *props = class_copyPropertyList(cls, &propCount);
                    for (unsigned int i = 0; i < propCount; i++) {
                        NSString *propName = @(property_getName(props[i]));
                        if ([propName.lowercaseString containsString:@"url"] ||
                            [propName.lowercaseString containsString:@"path"] ||
                            [propName.lowercaseString containsString:@"file"]) {
                            @try {
                                id val = [media valueForKey:propName];
                                if ([val isKindOfClass:[NSURL class]]) {
                                    free(props);
                                    return val;
                                }
                                if ([val isKindOfClass:[NSString class]] &&
                                    [(NSString *)val hasPrefix:@"/"]) {
                                    NSURL *url = [NSURL fileURLWithPath:val];
                                    if ([[NSFileManager defaultManager] fileExistsAtPath:val]) {
                                        free(props);
                                        return url;
                                    }
                                }
                            } @catch (NSException *e) {}
                        }
                    }
                    free(props);
                    cls = class_getSuperclass(cls);
                }
            }
        }
    } @catch (NSException *e) {}

    return nil;
}

@end

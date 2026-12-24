//
//  SpliceKitCaptionPanelTranscriptionWords.m
//  Normalizes word timing and groups caption words into segments.
//

#import "SpliceKitCaptionPanelInternal.h"

@implementation SpliceKitCaptionPanel (TranscriptionWords)

- (double)captionFrameDurationSeconds {
    double frameDuration = 0;
    if (self.fdNum > 0 && self.fdDen > 0) {
        frameDuration = (double)self.fdNum / (double)self.fdDen;
    }
    if ((!isfinite(frameDuration) || frameDuration <= 0) &&
        self.frameRate > 0 && isfinite(self.frameRate)) {
        frameDuration = 1.0 / self.frameRate;
    }
    if (!isfinite(frameDuration) || frameDuration <= 0) {
        frameDuration = 1.0 / 30.0;
    }
    return frameDuration;
}

- (NSArray<SpliceKitTranscriptWord *> *)normalizedCaptionWordsFromWords:(NSArray<SpliceKitTranscriptWord *> *)words
                                                                 context:(NSString *)context {
    if (words.count == 0) return @[];

    double minDuration = MAX([self captionFrameDurationSeconds], 0.001);
    NSCharacterSet *trimSet = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSMutableArray<SpliceKitTranscriptWord *> *validWords = [NSMutableArray arrayWithCapacity:words.count];

    NSUInteger droppedWords = 0;
    NSUInteger clampedStarts = 0;
    NSUInteger repairedDurations = 0;
    NSUInteger trimmedOverlaps = 0;
    NSUInteger cappedToNextStart = 0;

    for (SpliceKitTranscriptWord *word in words) {
        if (![word isKindOfClass:[SpliceKitTranscriptWord class]]) {
            droppedWords++;
            continue;
        }

        NSString *trimmedText = [word.text ?: @"" stringByTrimmingCharactersInSet:trimSet];
        if (trimmedText.length == 0) {
            droppedWords++;
            continue;
        }

        double start = word.startTime;
        double end = word.endTime;
        double duration = word.duration;
        if (!isfinite(start)) {
            droppedWords++;
            continue;
        }

        if (start < 0) {
            double usableDuration = (isfinite(end) && end > start) ? (end - start)
                : ((isfinite(duration) && duration > 0) ? duration : minDuration);
            start = 0;
            end = start + usableDuration;
            clampedStarts++;
        }

        if (!isfinite(end) || end <= start) {
            if (isfinite(duration) && duration > 0) {
                end = start + duration;
            } else {
                end = start + minDuration;
            }
            repairedDurations++;
        }

        if (!isfinite(end) || end <= start) {
            droppedWords++;
            continue;
        }

        word.text = trimmedText;
        word.startTime = start;
        word.endTime = end;
        word.duration = end - start;
        [validWords addObject:word];
    }

    [validWords sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
        if (a.startTime < b.startTime) return NSOrderedAscending;
        if (a.startTime > b.startTime) return NSOrderedDescending;
        if (a.endTime < b.endTime) return NSOrderedAscending;
        if (a.endTime > b.endTime) return NSOrderedDescending;
        return [(a.text ?: @"") compare:(b.text ?: @"") options:NSCaseInsensitiveSearch];
    }];

    for (NSUInteger i = 0; i < validWords.count; i++) {
        SpliceKitTranscriptWord *word = validWords[i];
        double start = word.startTime;
        double end = word.endTime;

        if (i + 1 < validWords.count) {
            SpliceKitTranscriptWord *next = validWords[i + 1];
            if (isfinite(next.startTime) && next.startTime > start && end > next.startTime) {
                end = next.startTime;
                cappedToNextStart++;
            }
        }

        if (i > 0) {
            SpliceKitTranscriptWord *previous = validWords[i - 1];
            if (start < previous.endTime) {
                double boundary = start + ((previous.endTime - start) * 0.5);
                double minPreviousEnd = previous.startTime + minDuration;
                double maxPreviousEnd = end - minDuration;
                if (maxPreviousEnd >= minPreviousEnd) {
                    boundary = MIN(MAX(boundary, minPreviousEnd), maxPreviousEnd);
                    previous.endTime = boundary;
                    previous.duration = previous.endTime - previous.startTime;
                    start = boundary;
                } else {
                    start = previous.endTime;
                }
                trimmedOverlaps++;
            }
        }

        if (end <= start) {
            end = start + minDuration;
            repairedDurations++;
        }

        word.startTime = start;
        word.endTime = end;
        word.duration = end - start;
    }

    for (NSUInteger i = 1; i < validWords.count; i++) {
        SpliceKitTranscriptWord *previous = validWords[i - 1];
        SpliceKitTranscriptWord *word = validWords[i];
        if (word.startTime < previous.endTime) {
            word.startTime = previous.endTime;
            if (word.endTime <= word.startTime) {
                word.endTime = word.startTime + minDuration;
                repairedDurations++;
            }
            word.duration = word.endTime - word.startTime;
            trimmedOverlaps++;
        }
    }

    for (NSUInteger i = 0; i < validWords.count; i++) {
        validWords[i].wordIndex = i;
    }

    if (droppedWords > 0 || clampedStarts > 0 || repairedDurations > 0 ||
        trimmedOverlaps > 0 || cappedToNextStart > 0) {
        SpliceKit_log(@"[Captions][Timing] %@ normalized %lu words: dropped=%lu clampedStarts=%lu repairedDurations=%lu overlapRepairs=%lu cappedToNext=%lu",
                      context ?: @"caption words",
                      (unsigned long)validWords.count,
                      (unsigned long)droppedWords,
                      (unsigned long)clampedStarts,
                      (unsigned long)repairedDurations,
                      (unsigned long)trimmedOverlaps,
                      (unsigned long)cappedToNextStart);
    } else {
        SpliceKit_log(@"[Captions][Timing] %@ normalized %lu words with no repairs",
                      context ?: @"caption words",
                      (unsigned long)validWords.count);
    }

    return [validWords copy];
}

- (void)setWordsManually:(NSArray<NSDictionary *> *)wordDicts {
    NSMutableArray<SpliceKitTranscriptWord *> *words = [NSMutableArray arrayWithCapacity:wordDicts.count];
    for (NSUInteger i = 0; i < wordDicts.count; i++) {
        NSDictionary *d = wordDicts[i];
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        SpliceKitTranscriptWord *w = [[SpliceKitTranscriptWord alloc] init];
        w.text = d[@"text"] ?: d[@"word"] ?: @"";
        w.startTime = [d[@"startTime"] doubleValue];
        double explicitEnd = d[@"endTime"] ? [d[@"endTime"] doubleValue] : NAN;
        double duration = [d[@"duration"] doubleValue];
        if ((!isfinite(duration) || duration <= 0) && isfinite(explicitEnd) && explicitEnd > w.startTime) {
            duration = explicitEnd - w.startTime;
        }
        w.duration = duration;
        w.endTime = isfinite(explicitEnd) && explicitEnd > w.startTime ? explicitEnd : (w.startTime + duration);
        w.confidence = d[@"confidence"] ? [d[@"confidence"] doubleValue] : 1.0;
        w.wordIndex = i;
        w.speaker = d[@"speaker"] ?: @"Unknown";
        w.clipHandle = d[@"clipHandle"];
        w.clipTimelineStart = [d[@"clipTimelineStart"] doubleValue];
        w.sourceMediaOffset = [d[@"sourceMediaOffset"] doubleValue];
        w.sourceMediaTime = [d[@"sourceMediaTime"] doubleValue];
        w.sourceMediaPath = d[@"sourceMediaPath"];
        [words addObject:w];
    }

    NSArray<SpliceKitTranscriptWord *> *normalizedWords =
        [self normalizedCaptionWordsFromWords:words context:@"Manual caption words"];
    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        [self.mutableWords addObjectsFromArray:normalizedWords];
    }
    self.status = SpliceKitCaptionStatusReady;
    [self regroupSegments];
}

#pragma mark - Word Grouping
- (void)regroupSegments {
    NSMutableArray<SpliceKitCaptionSegment *> *segments = [NSMutableArray array];
    NSArray *words = nil;
    @synchronized (self.mutableWords) {
        words = [self.mutableWords copy];
    }
    if (words.count == 0) {
        self.mutableSegments = segments;
        return;
    }

    NSMutableArray<SpliceKitTranscriptWord *> *group = [NSMutableArray array];
    NSUInteger segIdx = 0;

    for (NSUInteger i = 0; i < words.count; i++) {
        SpliceKitTranscriptWord *word = words[i];
        BOOL shouldBreak = NO;

        // Force break on silence gaps (0.5s for social, 1.0s for others)
        if (group.count > 0) {
            double gap = word.startTime - ((SpliceKitTranscriptWord *)group.lastObject).endTime;
            double silenceThreshold = (self.groupingMode == SpliceKitCaptionGroupingSocial) ? 0.5 : 1.0;
            if (gap > silenceThreshold) shouldBreak = YES;
        }

        if (!shouldBreak && group.count > 0) {
            switch (self.groupingMode) {
                case SpliceKitCaptionGroupingByWordCount:
                    shouldBreak = (group.count >= self.maxWordsPerSegment);
                    break;
                case SpliceKitCaptionGroupingBySentence: {
                    NSString *prevText = ((SpliceKitTranscriptWord *)group.lastObject).text;
                    shouldBreak = [prevText hasSuffix:@"."] || [prevText hasSuffix:@"!"] ||
                                  [prevText hasSuffix:@"?"] || [prevText hasSuffix:@";"];
                    if (!shouldBreak) shouldBreak = (group.count >= 8);
                    break;
                }
                case SpliceKitCaptionGroupingByTime: {
                    double groupStart = ((SpliceKitTranscriptWord *)group.firstObject).startTime;
                    shouldBreak = (word.endTime - groupStart) > self.maxSecondsPerSegment;
                    break;
                }
                case SpliceKitCaptionGroupingByCharCount: {
                    NSUInteger totalChars = 0;
                    for (SpliceKitTranscriptWord *w in group) totalChars += w.text.length + 1;
                    shouldBreak = (totalChars + word.text.length > self.maxCharsPerSegment);
                    break;
                }
                case SpliceKitCaptionGroupingSocial: {
                    // Optimized for social media: 2-3 words, break on short pauses & punctuation
                    NSString *prevText = ((SpliceKitTranscriptWord *)group.lastObject).text;
                    BOOL sentenceEnd = [prevText hasSuffix:@"."] || [prevText hasSuffix:@"!"]
                                    || [prevText hasSuffix:@"?"];
                    BOOL hitMax = (group.count >= 3);
                    shouldBreak = sentenceEnd || hitMax;
                    break;
                }
            }
        }

        if (shouldBreak && group.count > 0) {
            SpliceKitCaptionSegment *seg = [self segmentFromWords:group index:segIdx++];
            [segments addObject:seg];
            [group removeAllObjects];
        }
        [group addObject:word];
    }

    // Flush remaining
    if (group.count > 0) {
        [segments addObject:[self segmentFromWords:group index:segIdx]];
    }

    self.mutableSegments = segments;
    SpliceKit_log(@"[Captions] Grouped %lu words into %lu segments",
                  (unsigned long)words.count, (unsigned long)segments.count);
    if (!self.suppressPersistenceWrites) {
        [self persistCaptionDraftStateForCurrentSequence];
    }
}

- (SpliceKitCaptionSegment *)segmentFromWords:(NSArray *)words index:(NSUInteger)idx {
    SpliceKitCaptionSegment *seg = [[SpliceKitCaptionSegment alloc] init];
    seg.words = [words copy];
    seg.startTime = ((SpliceKitTranscriptWord *)words.firstObject).startTime;
    seg.endTime = ((SpliceKitTranscriptWord *)words.lastObject).endTime;
    seg.duration = seg.endTime - seg.startTime;
    NSMutableArray *texts = [NSMutableArray array];
    for (SpliceKitTranscriptWord *w in words) { [texts addObject:w.text ?: @""]; }
    seg.text = [texts componentsJoinedByString:@" "];
    seg.segmentIndex = idx;
    return seg;
}

@end

//
//  SpliceKitCaptionPanelPersistence.m
//  Saves and restores caption drafts and generation state for the active sequence.
//

#import "SpliceKitCaptionPanelInternal.h"

@implementation SpliceKitCaptionPanel (Persistence)

- (NSDictionary *)captionDraftGroupingDictionary {
    return @{
        @"mode": @[@"words", @"sentence", @"time", @"chars", @"social"][(NSUInteger)MIN(self.groupingMode, 4)],
        @"maxWords": @(self.maxWordsPerSegment),
        @"maxChars": @(self.maxCharsPerSegment),
        @"maxSeconds": @(self.maxSecondsPerSegment),
    };
}

- (NSDictionary *)captionTranscriptPersistenceSection {
    NSMutableArray *wordDicts = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            [wordDicts addObject:SpliceKitCaption_transcriptWordToDictionary(word)];
        }
    }
    return @{
        @"status": @"ready",
        @"frameRate": @(self.frameRate),
        @"words": wordDicts,
    };
}

- (void)ensurePersistedStateLoaded {
    if (self.status == SpliceKitCaptionStatusTranscribing ||
        self.status == SpliceKitCaptionStatusGenerating) {
        return;
    }
    if (self.mutableWords.count > 0) return;
    [self restorePersistedStateForCurrentSequenceIfNeeded];
}

- (void)persistCaptionDraftStateForCurrentSequence {
    if (self.suppressPersistenceWrites) return;

    id sequence = SpliceKitCaption_currentSequence();
    if (!sequence) return;

    NSMutableDictionary *state = [[SpliceKit_loadSequenceState(sequence) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
    NSMutableDictionary *captions = [[state[@"captions"] isKindOfClass:[NSDictionary class]]
        ? [state[@"captions"] mutableCopy]
        : [NSMutableDictionary dictionary] mutableCopy];
    captions[@"draftStyle"] = [self.style toDictionary];
    captions[@"draftGrouping"] = [self captionDraftGroupingDictionary];
    state[@"captions"] = captions;
    if (self.mutableWords.count > 0) {
        state[@"transcript"] = [self captionTranscriptPersistenceSection];
    }

    NSError *error = nil;
    if (!SpliceKit_saveSequenceState(sequence, state, &error) && error) {
        SpliceKit_log(@"[Captions] Failed to persist draft state: %@", error.localizedDescription);
    }
}

- (void)persistGeneratedCaptionState {
    if (self.suppressPersistenceWrites) return;

    id sequence = SpliceKitCaption_currentSequence();
    if (!sequence) return;

    NSMutableDictionary *state = [[SpliceKit_loadSequenceState(sequence) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
    NSMutableDictionary *captions = [[state[@"captions"] isKindOfClass:[NSDictionary class]]
        ? [state[@"captions"] mutableCopy]
        : [NSMutableDictionary dictionary] mutableCopy];
    captions[@"draftStyle"] = [self.style toDictionary];
    captions[@"draftGrouping"] = [self captionDraftGroupingDictionary];
    // Titles from earlier versions needed these to be repaired after a relaunch.
    // Current titles keep their text and position in the project.
    [captions removeObjectsForKeys:@[ @"generatedStyle", @"generatedRuntimeEntries",
                                      @"generatedStorylineName", @"generatedAt" ]];
    state[@"captions"] = captions;
    if (self.mutableWords.count > 0) {
        state[@"transcript"] = [self captionTranscriptPersistenceSection];
    }

    NSError *error = nil;
    if (!SpliceKit_saveSequenceState(sequence, state, &error) && error) {
        SpliceKit_log(@"[Captions] Failed to persist generated caption state: %@", error.localizedDescription);
    }
    self.lastHeadlessRestoredSequenceKey = nil;
    self.lastHealedSequenceKey = nil;
}

id SpliceKitCaption_currentSequence(void) {
    id tm = SpliceKit_getActiveTimelineModule();
    if (!tm) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(tm, NSSelectorFromString(@"sequence"));
}

#pragma mark - Persistence Restore
- (void)restorePersistedStateForCurrentSequenceIfNeeded {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self restorePersistedStateForCurrentSequenceIfNeeded];
        });
        return;
    }

    id sequence = SpliceKitCaption_currentSequence();
    if (!sequence) return;

    NSString *sequenceKey = SpliceKit_sequenceIdentity(sequence)[@"cacheKey"];
    if (sequenceKey.length > 0 &&
        [self.lastRestoredSequenceKey isEqualToString:sequenceKey] &&
        self.mutableWords.count > 0) return;

    NSDictionary *state = SpliceKit_loadSequenceState(sequence);
    NSDictionary *captions = [state[@"captions"] isKindOfClass:[NSDictionary class]] ? state[@"captions"] : nil;
    NSDictionary *transcript = [state[@"transcript"] isKindOfClass:[NSDictionary class]] ? state[@"transcript"] : nil;
    if (!captions && !transcript) return;

    self.suppressPersistenceWrites = YES;

    NSDictionary *draftStyle = [captions[@"draftStyle"] isKindOfClass:[NSDictionary class]] ? captions[@"draftStyle"] : nil;
    if (draftStyle) {
        _style = [SpliceKitCaptionStyle fromDictionary:draftStyle];
    }

    NSDictionary *draftGrouping = [captions[@"draftGrouping"] isKindOfClass:[NSDictionary class]] ? captions[@"draftGrouping"] : nil;
    if (draftGrouping) {
        NSString *mode = draftGrouping[@"mode"];
        if ([mode isEqualToString:@"sentence"]) self.groupingMode = SpliceKitCaptionGroupingBySentence;
        else if ([mode isEqualToString:@"time"]) self.groupingMode = SpliceKitCaptionGroupingByTime;
        else if ([mode isEqualToString:@"chars"]) self.groupingMode = SpliceKitCaptionGroupingByCharCount;
        else if ([mode isEqualToString:@"social"]) self.groupingMode = SpliceKitCaptionGroupingSocial;
        else self.groupingMode = SpliceKitCaptionGroupingByWordCount;

        if (draftGrouping[@"maxWords"]) self.maxWordsPerSegment = [draftGrouping[@"maxWords"] unsignedIntegerValue];
        if (draftGrouping[@"maxChars"]) self.maxCharsPerSegment = [draftGrouping[@"maxChars"] unsignedIntegerValue];
        if (draftGrouping[@"maxSeconds"]) self.maxSecondsPerSegment = [draftGrouping[@"maxSeconds"] doubleValue];
    }

    NSArray *wordDicts = [transcript[@"words"] isKindOfClass:[NSArray class]] ? transcript[@"words"] : nil;
    if (wordDicts.count > 0) {
        NSMutableArray<SpliceKitTranscriptWord *> *restoredWords = [NSMutableArray arrayWithCapacity:wordDicts.count];
        for (NSDictionary *wordDict in wordDicts) {
            SpliceKitTranscriptWord *word = SpliceKitCaption_transcriptWordFromDictionary(wordDict);
            if (word) [restoredWords addObject:word];
        }
        NSArray<SpliceKitTranscriptWord *> *normalizedWords =
            [self normalizedCaptionWordsFromWords:restoredWords context:@"Restored caption words"];
        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
            [self.mutableWords addObjectsFromArray:normalizedWords];
        }
        self.status = SpliceKitCaptionStatusReady;
        self.errorMessage = nil;
        if (transcript[@"frameRate"]) self.frameRate = [transcript[@"frameRate"] doubleValue];
        [self regroupSegments];
    }

    self.lastRestoredSequenceKey = sequenceKey;
    if (self.panel) {
        [self syncUIFromStyle];
        if (self.mutableWords.count > 0) {
            self.statusLabel.stringValue = [NSString stringWithFormat:@"%lu words, %lu segments (restored)",
                (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSegments.count];
        }
    }

    self.suppressPersistenceWrites = NO;
}

#pragma mark - State
- (NSDictionary *)getState {
    [self ensurePersistedStateLoaded];

    NSMutableDictionary *state = [NSMutableDictionary dictionary];

    switch (self.status) {
        case SpliceKitCaptionStatusIdle: state[@"status"] = @"idle"; break;
        case SpliceKitCaptionStatusTranscribing: state[@"status"] = @"transcribing"; break;
        case SpliceKitCaptionStatusReady: state[@"status"] = @"ready"; break;
        case SpliceKitCaptionStatusGenerating: state[@"status"] = @"generating"; break;
        case SpliceKitCaptionStatusError: state[@"status"] = @"error"; break;
    }

    state[@"wordCount"] = @(self.mutableWords.count);
    state[@"segmentCount"] = @(self.mutableSegments.count);
    state[@"style"] = [self.style toDictionary];

    if (self.errorMessage) state[@"error"] = self.errorMessage;
    if (self.lastGenerateResult) state[@"lastGenerateResult"] = self.lastGenerateResult;

    // Segments
    NSMutableArray *segDicts = [NSMutableArray array];
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        [segDicts addObject:[seg toDictionary]];
    }
    state[@"segments"] = segDicts;

    // Grouping
    state[@"grouping"] = @{
        @"mode": @[@"words", @"sentence", @"time", @"chars", @"social"][(NSUInteger)MIN(self.groupingMode, 4)],
        @"maxWords": @(self.maxWordsPerSegment),
        @"maxChars": @(self.maxCharsPerSegment),
        @"maxSeconds": @(self.maxSecondsPerSegment),
    };

    return state;
}

@end

//
//  SpliceKitTranscriptPanelState.m
//  Persists per-sequence transcripts and exposes the current transcript state.
//

#import "SpliceKitTranscriptPanelInternal.h"

@implementation SpliceKitTranscriptPanel (State)

- (id)currentSequence {
    __block id sequence = nil;
    SpliceKit_executeOnMainThread(^{
        id timeline = [self getActiveTimelineModule];
        if ([timeline respondsToSelector:@selector(sequence)]) {
            sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
        }
    });
    return sequence;
}

- (void)ensurePersistedStateLoaded {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self ensurePersistedStateLoaded]; });
        return;
    }
    if (self.status == SpliceKitTranscriptStatusTranscribing) return;

    // Check if the current sequence matches what we have in memory.
    // If the sequence changed (project switch), we need to restore/clear even if words exist.
    id sequence = [self currentSequence];
    if (self.status == SpliceKitTranscriptStatusError && sequence == self.transcriptionSequence) return;

    // No sequence (empty timeline or no project) — clear stale data
    if (!sequence && self.mutableWords.count > 0) {
        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        self.status = SpliceKitTranscriptStatusIdle;
        self.lastRestoredSequenceKey = nil;
        if (self.panel) {
            [self rebuildTextView];
            self.deleteSilencesButton.enabled = NO;
            [self updateStatusUI:@"No project open. Open a project and tap Transcribe."];
        }
        return;
    }

    if (sequence) {
        NSDictionary *state = SpliceKit_loadSequenceState(sequence);
        NSString *currentKey = [state[@"sequenceIdentity"] isKindOfClass:[NSDictionary class]]
            ? SpliceKit_jsonString(state[@"sequenceIdentity"][@"cacheKey"]) : nil;

        // If we have words in memory, check they belong to the current sequence.
        // After restart lastRestoredSequenceKey is nil — always validate in that case.
        if (self.mutableWords.count > 0) {
            BOOL keyMismatch = NO;
            if (self.lastRestoredSequenceKey.length == 0) {
                // After restart: we have words but don't know which sequence they're from.
                // Trigger a restore which will load the correct data for this sequence.
                keyMismatch = YES;
            } else if (currentKey.length > 0 && ![self.lastRestoredSequenceKey isEqualToString:currentKey]) {
                keyMismatch = YES;
            }
            if (keyMismatch) {
                [self restorePersistedStateForCurrentSequenceIfNeeded];
                return;
            }
            return; // Words are loaded and match current sequence
        }
    }

    // No words in memory — try to restore from persistence
    [self restorePersistedStateForCurrentSequenceIfNeeded];
}

- (NSDictionary *)transcriptPersistenceSection {
    NSMutableArray *wordDicts = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            [wordDicts addObject:SpliceKitTranscript_wordToDictionary(word)];
        }
    }

    NSMutableArray *silenceDicts = [NSMutableArray array];
    for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
        [silenceDicts addObject:SpliceKitTranscript_silenceToDictionary(silence)];
    }

    NSMutableDictionary *section = [@{
        @"status": @"ready",
        @"formatVersion": @2,
        @"frameRate": @(self.frameRate),
        @"silenceThreshold": @(self.silenceThreshold),
        @"speakerDetectionEnabled": @(self.speakerDetectionEnabled),
        @"words": wordDicts,
        @"silences": silenceDicts,
    } mutableCopy];

    NSString *engineName = (self.engine == SpliceKitTranscriptEngineFCPNative) ? @"fcpNative" :
                           (self.engine == SpliceKitTranscriptEngineParakeet) ? @"parakeet" : @"appleSpeech";
    section[@"engine"] = engineName;
    if (self.engine == SpliceKitTranscriptEngineParakeet) {
        section[@"parakeetModel"] = self.parakeetModelVersion ?: @"v3";
    }
    if (self.fullText.length > 0) {
        section[@"text"] = self.fullText;
    }
    return section;
}

- (void)persistTranscriptStateForCurrentSequence {
    if (self.suppressPersistenceWrites || self.mutableWords.count == 0) return;

    id sequence = [self currentSequence];
    if (!sequence) return;

    NSMutableDictionary *state = [[SpliceKit_loadSequenceState(sequence) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
    state[@"transcript"] = [self transcriptPersistenceSection];

    NSError *error = nil;
    if (!SpliceKit_saveSequenceState(sequence, state, &error) && error) {
        SpliceKit_log(@"[Transcript] Failed to persist transcript state: %@", error.localizedDescription);
    }
}

- (void)restorePersistedStateForCurrentSequenceIfNeeded {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{
            [self restorePersistedStateForCurrentSequenceIfNeeded];
        });
        return;
    }
    if (self.transcriptionJob) return;

    id sequence = [self currentSequence];
    if (!sequence) return;

    NSDictionary *state = SpliceKit_loadSequenceState(sequence);
    NSDictionary *transcript = [state[@"transcript"] isKindOfClass:[NSDictionary class]] ? state[@"transcript"] : nil;
    NSArray *wordDicts = [transcript[@"words"] isKindOfClass:[NSArray class]] ? transcript[@"words"] : nil;
    NSString *engineName = [transcript[@"engine"] isKindOfClass:[NSString class]] ? transcript[@"engine"] : nil;
    NSInteger formatVersion = [transcript[@"formatVersion"] respondsToSelector:@selector(integerValue)]
        ? [transcript[@"formatVersion"] integerValue] : 0;

    // Check if the sequence changed — if so, clear stale transcript from previous project
    NSString *sequenceKey = [state[@"sequenceIdentity"] isKindOfClass:[NSDictionary class]]
        ? SpliceKit_jsonString(state[@"sequenceIdentity"][@"cacheKey"]) : nil;
    if (sequenceKey.length > 0 &&
        self.lastRestoredSequenceKey.length > 0 &&
        ![self.lastRestoredSequenceKey isEqualToString:sequenceKey]) {
        // Sequence changed — clear old transcript data
        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        self.status = SpliceKitTranscriptStatusIdle;
        self.lastRestoredSequenceKey = sequenceKey;
        if (self.panel) {
            [self rebuildTextView];
            self.deleteSilencesButton.enabled = NO;
            [self updateStatusUI:@"Project changed. Tap Refresh to transcribe."];
        }
    }

    if (!transcript || wordDicts.count == 0) return;

    // Older FCP Native transcripts stored source-relative word times, which causes
    // playback highlighting to jump between clips after restoring cached state.
    if ([engineName isEqualToString:@"fcpNative"] && formatVersion < 2) {
        NSMutableDictionary *mutableState = [state mutableCopy] ?: [NSMutableDictionary dictionary];
        [mutableState removeObjectForKey:@"transcript"];
        SpliceKit_saveSequenceState(sequence, mutableState, nil);

        @synchronized (self.mutableWords) {
            [self.mutableWords removeAllObjects];
        }
        [self.mutableSilences removeAllObjects];
        self.fullText = nil;
        self.status = SpliceKitTranscriptStatusIdle;
        self.errorMessage = nil;
        self.lastRestoredSequenceKey = sequenceKey;

        if (self.panel) {
            [self rebuildTextView];
            self.deleteSilencesButton.enabled = NO;
            [self updateStatusUI:@"Transcript needs refresh after update. Tap Refresh to rebuild."];
        }
        return;
    }

    if (sequenceKey.length > 0 &&
        [self.lastRestoredSequenceKey isEqualToString:sequenceKey] &&
        self.mutableWords.count > 0) {
        return;
    }

    self.suppressPersistenceWrites = YES;
    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
        for (NSDictionary *wordDict in wordDicts) {
            SpliceKitTranscriptWord *word = SpliceKitTranscript_wordFromDictionary(wordDict);
            if (word) [self.mutableWords addObject:word];
        }
        [self.mutableWords sortUsingComparator:^NSComparisonResult(SpliceKitTranscriptWord *a, SpliceKitTranscriptWord *b) {
            if (a.startTime < b.startTime) return NSOrderedAscending;
            if (a.startTime > b.startTime) return NSOrderedDescending;
            return NSOrderedSame;
        }];
        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
            self.mutableWords[i].wordIndex = i;
        }
    }

    [self.mutableSilences removeAllObjects];
    NSArray *silenceDicts = [transcript[@"silences"] isKindOfClass:[NSArray class]] ? transcript[@"silences"] : nil;
    for (NSDictionary *silenceDict in silenceDicts) {
        SpliceKitTranscriptSilence *silence = SpliceKitTranscript_silenceFromDictionary(silenceDict);
        if (silence) [self.mutableSilences addObject:silence];
    }
    if (self.mutableSilences.count == 0) {
        [self detectSilences];
    }

    if ([engineName isEqualToString:@"fcpNative"]) {
        self.engine = SpliceKitTranscriptEngineFCPNative;
    } else if ([engineName isEqualToString:@"appleSpeech"]) {
        self.engine = SpliceKitTranscriptEngineAppleSpeech;
    } else {
        self.engine = SpliceKitTranscriptEngineParakeet;
    }
    if ([transcript[@"parakeetModel"] isKindOfClass:[NSString class]]) {
        self.parakeetModelVersion = transcript[@"parakeetModel"];
    }
    double frameRate = [SpliceKit_jsonNumber(transcript[@"frameRate"]) doubleValue];
    double threshold = [SpliceKit_jsonNumber(transcript[@"silenceThreshold"]) doubleValue];
    if (frameRate > 0) self.frameRate = frameRate;
    if (threshold > 0) self.silenceThreshold = threshold;
    self.speakerDetectionEnabled = [SpliceKit_jsonNumber(transcript[@"speakerDetectionEnabled"]) boolValue];
    self.fullText = [transcript[@"text"] isKindOfClass:[NSString class]] ? transcript[@"text"] : nil;
    self.status = SpliceKitTranscriptStatusReady;
    self.errorMessage = nil;
    self.lastRestoredSequenceKey = sequenceKey;

    if (self.panel) {
        [self updateSpeakerCheckboxState];
        if (self.engine == SpliceKitTranscriptEngineAppleSpeech) {
            [self.enginePopup selectItemWithTitle:@"Apple Speech"];
        } else if (self.engine == SpliceKitTranscriptEngineParakeet) {
            NSString *title = [self.parakeetModelVersion isEqualToString:@"v2"] ? @"Parakeet v2" : @"Parakeet v3";
            [self.enginePopup selectItemWithTitle:title];
        } else {
            [self.enginePopup selectItemWithTitle:@"FCP Native"];
        }
        self.speakerDetectionCheckbox.state = self.speakerDetectionEnabled ? NSControlStateValueOn : NSControlStateValueOff;
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = (self.mutableSilences.count > 0);
        [self updateStatusUI:[NSString stringWithFormat:@"%lu words, %lu pauses (restored)",
            (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSilences.count]];
    }

    self.suppressPersistenceWrites = NO;
}

- (void)clearTranscript {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self clearTranscript]; });
        return;
    }

    @synchronized (self.mutableWords) {
        [self.mutableWords removeAllObjects];
    }
    [self.mutableSilences removeAllObjects];
    self.fullText = nil;
    self.status = SpliceKitTranscriptStatusIdle;
    self.errorMessage = nil;
    self.lastRestoredSequenceKey = nil;
    self.transcriptionJob = nil;
    self.transcriptionSequence = nil;
    [self stopTranscriptionProgress];

    // Remove persisted transcript for current sequence
    id sequence = [self currentSequence];
    if (sequence) {
        NSMutableDictionary *state = [[SpliceKit_loadSequenceState(sequence) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
        [state removeObjectForKey:@"transcript"];
        NSError *error = nil;
        SpliceKit_saveSequenceState(sequence, state, &error);
    }

    if (self.panel) {
        [self rebuildTextView];
        self.deleteSilencesButton.enabled = NO;
        [self updateStatusUI:@"Transcript cleared."];
    }

    SpliceKit_log(@"[Transcript] Transcript cleared");
}

- (NSDictionary *)getState {
    if (![NSThread isMainThread]) {
        __block NSDictionary *state = nil;
        SpliceKit_executeOnMainThread(^{ state = [self getState]; });
        return state ?: @{@"error": @"Could not read transcript state"};
    }
    [self ensurePersistedStateLoaded];

    NSMutableDictionary *state = [NSMutableDictionary dictionary];

    switch (self.status) {
        case SpliceKitTranscriptStatusIdle:        state[@"status"] = @"idle"; break;
        case SpliceKitTranscriptStatusTranscribing: state[@"status"] = @"transcribing"; break;
        case SpliceKitTranscriptStatusReady:       state[@"status"] = @"ready"; break;
        case SpliceKitTranscriptStatusError:       state[@"status"] = @"error"; break;
    }

    state[@"visible"] = @(self.isVisible);
    state[@"wordCount"] = @(self.mutableWords.count);
    state[@"silenceCount"] = @(self.mutableSilences.count);
    state[@"silenceThreshold"] = @(self.silenceThreshold);
    state[@"frameRate"] = @(self.frameRate);
    state[@"engine"] = (self.engine == SpliceKitTranscriptEngineFCPNative) ? @"fcpNative" :
                       (self.engine == SpliceKitTranscriptEngineParakeet) ? @"parakeet" : @"appleSpeech";
    if (self.engine == SpliceKitTranscriptEngineParakeet) {
        state[@"parakeetModel"] = self.parakeetModelVersion ?: @"v3";
    }
    state[@"speakerDetectionAvailable"] = @(SpliceKitTranscript_isSpeakerDiarizationAvailable());
    state[@"speakerDetectionEnabled"] = @(self.speakerDetectionEnabled);

    if (self.errorMessage) {
        state[@"errorMessage"] = self.errorMessage;
    }

    if (self.fullText) {
        state[@"text"] = self.fullText;
    }

    if (self.status == SpliceKitTranscriptStatusTranscribing) {
        state[@"progress"] = @{
            @"completed": @(self.completedTranscriptions),
            @"total": @(self.totalTranscriptions)
        };
    }

    if (self.mutableWords.count > 0) {
        NSMutableArray *wordList = [NSMutableArray array];
        @synchronized (self.mutableWords) {
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                [wordList addObject:@{
                    @"index": @(word.wordIndex),
                    @"text": word.text ?: @"",
                    @"startTime": @(word.startTime),
                    @"endTime": @(word.endTime),
                    @"duration": @(word.duration),
                    @"confidence": @(word.confidence),
                    @"speaker": word.speaker ?: @"Unknown"
                }];
            }
        }
        state[@"words"] = wordList;
    }

    if (self.mutableSilences.count > 0) {
        NSMutableArray *silenceList = [NSMutableArray array];
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            [silenceList addObject:@{
                @"startTime": @(silence.startTime),
                @"endTime": @(silence.endTime),
                @"duration": @(silence.duration),
                @"afterWordIndex": @(silence.afterWordIndex),
                @"startTimecode": SpliceKitTranscript_timecodeFromSeconds(silence.startTime, self.frameRate),
                @"endTimecode": SpliceKitTranscript_timecodeFromSeconds(silence.endTime, self.frameRate),
            }];
        }
        state[@"silences"] = silenceList;
    }

    // Gap histogram — helps users pick a useful silence threshold
    if (self.mutableWords.count >= 2) {
        NSUInteger gaps01 = 0, gaps03 = 0, gaps05 = 0, gaps10 = 0, gaps20 = 0, gaps50 = 0;
        @synchronized (self.mutableWords) {
            for (NSUInteger i = 0; i < self.mutableWords.count - 1; i++) {
                SpliceKitTranscriptWord *current = self.mutableWords[i];
                SpliceKitTranscriptWord *next = self.mutableWords[i + 1];
                double gap = next.startTime - current.endTime;
                // Also count intra-word gaps from suspiciously long words
                double wordExcess = current.duration - 1.0;
                double effectiveGap = MAX(gap, wordExcess);
                if (effectiveGap >= 0.1) gaps01++;
                if (effectiveGap >= 0.3) gaps03++;
                if (effectiveGap >= 0.5) gaps05++;
                if (effectiveGap >= 1.0) gaps10++;
                if (effectiveGap >= 2.0) gaps20++;
                if (effectiveGap >= 5.0) gaps50++;
            }
        }
        state[@"gapBuckets"] = @{
            @"0.1+": @(gaps01),
            @"0.3+": @(gaps03),
            @"0.5+": @(gaps05),
            @"1.0+": @(gaps10),
            @"2.0+": @(gaps20),
            @"5.0+": @(gaps50),
        };
    }

    return state;
}

@end

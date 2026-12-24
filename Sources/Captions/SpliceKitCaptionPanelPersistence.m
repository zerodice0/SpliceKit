//
//  SpliceKitCaptionPanelPersistence.m
//  Saves and restores caption drafts and generation state and repairs persisted timeline titles.
//

#import "SpliceKitCaptionPanelInternal.h"

static id SpliceKitCaption_currentSequence(void);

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

static void SpliceKitCaption_refreshRestoredEffectText(id effect) {
    SEL refreshSel = NSSelectorFromString(@"_channelsChanged");
    if (![effect respondsToSelector:refreshSel]) return;
    @try {
        ((void (*)(id, SEL))objc_msgSend)(effect, refreshSel);
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions] Failed to refresh restored title text: %@", e.reason);
    }
}

static BOOL SpliceKitCaption_setGeneratorAttributedTextForPersistedRepair(id generator,
                                                                          NSAttributedString *text) {
    SEL effectSel = NSSelectorFromString(@"effect");
    id effect = [generator respondsToSelector:effectSel] ? ((id (*)(id, SEL))objc_msgSend)(generator, effectSel) : nil;
    SEL setTextSel = NSSelectorFromString(@"setText:forField:");
    if (!text || ![effect respondsToSelector:setTextSel]) return NO;

    SEL wantsXMLSel = NSSelectorFromString(@"wantsXMLStyledText");
    BOOL wantsXMLStyledText = NO;
    @try {
        if ([effect respondsToSelector:wantsXMLSel]) {
            wantsXMLStyledText = ((BOOL (*)(id, SEL))objc_msgSend)(effect, wantsXMLSel);
        }
    } @catch (__unused NSException *e) {}

    NSAttributedString *template = SpliceKitCaption_effectFieldAttributedText(effect);
    text = SpliceKitCaption_mergeAttributedTextWithTemplate(text, [template attributesAtIndex:0 effectiveRange:NULL]);
    SEL normalizeSel = NSSelectorFromString(@"_newAttributedString:forField:");
    if ([effect respondsToSelector:normalizeSel]) {
        @try {
            text = SpliceKitCaption_normalizeEffectText(effect, text);
        } @catch (NSException *e) {
            SpliceKit_log(@"[Captions] Failed to normalize restored title text: %@", e.reason);
        }
    }

    // Use effect-level text only; channel wrappers may not be ready at relaunch.
    @try {
        ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(effect, setTextSel, text, 0);
        SEL syncXMLSel = NSSelectorFromString(@"syncChannelStateForXMLExport");
        if (wantsXMLStyledText && [effect respondsToSelector:syncXMLSel]) {
            ((void (*)(id, SEL))objc_msgSend)(effect, syncXMLSel);
        }
        SEL saveSel = NSSelectorFromString(@"saveDirtyTextToEffectValues");
        if ([effect respondsToSelector:saveSel]) {
            ((void (*)(id, SEL))objc_msgSend)(effect, saveSel);
        }
        SpliceKitCaption_refreshRestoredEffectText(effect);
        for (NSNumber *delay in @[ @0.2, @0.75, @1.5 ]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                SpliceKitCaption_refreshRestoredEffectText(effect);
            });
        }
        return YES;
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions] Failed to restore attributed title text: %@", e.reason);
    }
    return NO;
}

static BOOL SpliceKitCaption_setGeneratorTextFields(id generator, NSString *text) {
    SEL effectSel = NSSelectorFromString(@"effect");
    id effect = [generator respondsToSelector:effectSel] ? ((id (*)(id, SEL))objc_msgSend)(generator, effectSel) : nil;
    SEL countSel = NSSelectorFromString(@"textFieldCount");
    SEL setTextSel = NSSelectorFromString(@"setTextString:forField:");
    if (![effect respondsToSelector:countSel] || ![effect respondsToSelector:setTextSel]) return NO;

    NSUInteger fieldCount = ((NSUInteger (*)(id, SEL))objc_msgSend)(effect, countSel);
    if (fieldCount == 0) return NO;
    for (NSUInteger i = 0; i < fieldCount; i++) {
        ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(effect, setTextSel, i == 0 ? text : @"", i);
    }

    SEL saveSel = NSSelectorFromString(@"saveDirtyTextToEffectValues");
    if ([effect respondsToSelector:saveSel]) {
        ((void (*)(id, SEL))objc_msgSend)(effect, saveSel);
    }
    return YES;
}

static BOOL SpliceKitCaption_storylineNameMatches(NSString *displayName) {
    if (displayName.length == 0) return NO;
    return [displayName isEqualToString:kSpliceKitCaptionStorylineName] ||
           [displayName isEqualToString:SpliceKitLegacyCaptionStorylineName()];
}

static BOOL SpliceKitCaption_effectiveRangeForObject(id primary,
                                                     id object,
                                                     double *startOut,
                                                     double *endOut) {
    if (startOut) *startOut = 0.0;
    if (endOut) *endOut = 0.0;
    if (!primary || !object) return NO;

    SEL rangeSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![primary respondsToSelector:rangeSel]) return NO;

    @try {
        SpliceKitCaption_CMTimeRange range =
            ((SpliceKitCaption_CMTimeRange (*)(id, SEL, id))STRET_MSG)(primary, rangeSel, object);
        if (range.start.timescale <= 0 || range.duration.timescale <= 0) return NO;
        double start = (double)range.start.value / (double)range.start.timescale;
        double duration = (double)range.duration.value / (double)range.duration.timescale;
        if (startOut) *startOut = start;
        if (endOut) *endOut = start + duration;
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

static NSArray *SpliceKitCaption_collectTitlesForPersistedStorylines(id sequence) {
    id primary = SpliceKitCaption_primaryObjectForSequence(sequence);
    if (!primary) return @[];

    SEL itemsSel = NSSelectorFromString(@"containedItems");
    NSArray *items = [primary respondsToSelector:itemsSel]
        ? ((id (*)(id, SEL))objc_msgSend)(primary, itemsSel)
        : nil;
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return @[];

    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    SEL displayNameSel = NSSelectorFromString(@"displayName");
    SEL containedSel = NSSelectorFromString(@"containedItems");
    NSMutableSet *seenTitles = [NSMutableSet set];
    NSMutableArray *titles = [NSMutableArray array];

    for (id item in items) {
        if (![item respondsToSelector:anchoredSel]) continue;
        id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
        NSArray *anchored = nil;
        if ([anchoredRaw isKindOfClass:[NSSet class]]) {
            anchored = [(NSSet *)anchoredRaw allObjects];
        } else if ([anchoredRaw isKindOfClass:[NSArray class]]) {
            anchored = anchoredRaw;
        }
        if (anchored.count == 0) continue;

        for (id anchoredObject in anchored) {
            NSString *displayName = nil;
            @try {
                if ([anchoredObject respondsToSelector:displayNameSel]) {
                    id name = ((id (*)(id, SEL))objc_msgSend)(anchoredObject, displayNameSel);
                    if ([name isKindOfClass:[NSString class]]) displayName = name;
                }
            } @catch (NSException *e) {}
            if (!SpliceKitCaption_storylineNameMatches(displayName)) continue;

            if ([anchoredObject respondsToSelector:containedSel]) {
                NSArray *contained = ((id (*)(id, SEL))objc_msgSend)(anchoredObject, containedSel);
                if (![contained isKindOfClass:[NSArray class]]) continue;
                for (id sub in contained) {
                    if (SpliceKitCaption_isGeneratorTitleObject(sub) &&
                        ![seenTitles containsObject:sub]) {
                        [seenTitles addObject:sub];
                        [titles addObject:sub];
                    }
                }
            } else if (SpliceKitCaption_isGeneratorTitleObject(anchoredObject) &&
                       ![seenTitles containsObject:anchoredObject]) {
                [seenTitles addObject:anchoredObject];
                [titles addObject:anchoredObject];
            }
        }
    }

    if (titles.count > 1) {
        [titles sortUsingComparator:^NSComparisonResult(id a, id b) {
            double aStart = 0.0, aEnd = 0.0, bStart = 0.0, bEnd = 0.0;
            BOOL hasARange = SpliceKitCaption_effectiveRangeForObject(primary, a, &aStart, &aEnd);
            BOOL hasBRange = SpliceKitCaption_effectiveRangeForObject(primary, b, &bStart, &bEnd);
            if (hasARange && hasBRange) {
                if (aStart < bStart) return NSOrderedAscending;
                if (aStart > bStart) return NSOrderedDescending;
                if (aEnd < bEnd) return NSOrderedAscending;
                if (aEnd > bEnd) return NSOrderedDescending;
            } else if (hasARange) {
                return NSOrderedAscending;
            } else if (hasBRange) {
                return NSOrderedDescending;
            }
            uintptr_t aPtr = (uintptr_t)(__bridge void *)a;
            uintptr_t bPtr = (uintptr_t)(__bridge void *)b;
            if (aPtr < bPtr) return NSOrderedAscending;
            if (aPtr > bPtr) return NSOrderedDescending;
            return NSOrderedSame;
        }];
    }

    return titles;
}

static id SpliceKitCaption_currentSequence(void) {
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

// Returns YES only when automatic restore should try again.
- (BOOL)repairPersistedCaptionsOnCurrentSequenceIfNeeded {
    if (![NSThread isMainThread]) {
        __block BOOL retry = NO;
        SpliceKit_executeOnMainThread(^{
            retry = [self repairPersistedCaptionsOnCurrentSequenceIfNeeded];
        });
        return retry;
    }

    id sequence = SpliceKitCaption_currentSequence();
    if (!sequence) return YES; // FCP may still be opening the project.

    NSString *sequenceKey = SpliceKit_sequenceIdentity(sequence)[@"cacheKey"];
    if (sequenceKey.length == 0) return YES;
    BOOL panelVisible = self.panel.isVisible;
    NSString *completedKey = panelVisible ? self.lastHealedSequenceKey : self.lastHeadlessRestoredSequenceKey;
    if ([completedKey isEqualToString:sequenceKey]) return NO;

    NSDictionary *state = SpliceKit_loadSequenceState(sequence);
    NSDictionary *captions = [state[@"captions"] isKindOfClass:[NSDictionary class]] ? state[@"captions"] : nil;
    NSArray *runtimeEntries = [captions[@"generatedRuntimeEntries"] isKindOfClass:[NSArray class]]
        ? captions[@"generatedRuntimeEntries"] : nil;
    NSDictionary *styleDict = [captions[@"generatedStyle"] isKindOfClass:[NSDictionary class]]
        ? captions[@"generatedStyle"] : nil;
    if (runtimeEntries.count == 0 || !styleDict) return NO;

    // Restore headlessly too: titles from earlier versions did not save their
    // Motion position in the project.
    SpliceKitCaptionStyle *generatedStyle = [SpliceKitCaptionStyle fromDictionary:styleDict];
    CGFloat yOffset = [self yOffsetForStyle:generatedStyle];
    BOOL needsPosition = (generatedStyle.position != SpliceKitCaptionPositionCenter || generatedStyle.customYOffset != 0);

    __block NSUInteger textRestoredCount = 0;
    __block NSUInteger plainFallbackCount = 0;
    __block NSUInteger styledAppliedCount = 0;
    __block NSUInteger styledExpectedCount = 0;
    __block NSUInteger titleCount = 0;
    __block NSUInteger positionAppliedCount = 0;
    SpliceKit_executeOnMainThread(^{
        NSArray *titles = SpliceKitCaption_collectTitlesForPersistedStorylines(sequence);
        titleCount = titles.count;
        NSUInteger count = MIN(titles.count, runtimeEntries.count);

        for (NSUInteger i = 0; i < count; i++) {
            id title = titles[i];
            NSDictionary *entry = runtimeEntries[i];
            NSString *text = [entry[@"text"] isKindOfClass:[NSString class]] ? entry[@"text"] : @"";
            NSArray *displayWords = [entry[@"words"] isKindOfClass:[NSArray class]] ? entry[@"words"] : nil;
            NSNumber *activeWordIndex = entry[@"activeWordIndex"];
            BOOL didRestoreTextForTitle = NO;

            @try {
                BOOL isHighlightEntry = ([activeWordIndex isKindOfClass:[NSNumber class]] &&
                                         displayWords.count > 0);
                if (isHighlightEntry) {
                    styledExpectedCount++;
                    NSAttributedString *highlighted =
                        SpliceKitCaption_makeHighlightedGeneratorAttributedStringFromWords(
                            displayWords, [activeWordIndex unsignedIntegerValue], generatedStyle);
                    if (SpliceKitCaption_setGeneratorAttributedTextForPersistedRepair(title, highlighted)) {
                        styledAppliedCount++;
                        textRestoredCount++;
                        didRestoreTextForTitle = YES;
                    }
                }

                if (!didRestoreTextForTitle && text.length > 0) {
                    if (SpliceKitCaption_setGeneratorTextFields(title, text)) {
                        textRestoredCount++;
                        plainFallbackCount++;
                        didRestoreTextForTitle = YES;
                    }
                }
            } @catch (NSException *e) {
                SpliceKit_log(@"[Captions] Failed to repair persisted title text: %@", e.reason);
            }

            if (needsPosition && SpliceKitCaption_applyGeneratorPositionYOffset(title, yOffset, NO)) {
                positionAppliedCount++;
            }
        }
    });

    if (textRestoredCount > 0) {
        SpliceKit_log(@"[Captions] Restored text for %lu/%lu persisted caption titles (styled=%lu/%lu plainFallback=%lu)%@",
                      (unsigned long)textRestoredCount,
                      (unsigned long)titleCount,
                      (unsigned long)styledAppliedCount,
                      (unsigned long)styledExpectedCount,
                      (unsigned long)plainFallbackCount,
                      panelVisible ? @" while panel was visible" : @" during relaunch");
    }

    NSUInteger expectedCount = MIN(titleCount, runtimeEntries.count);
    BOOL fullyRestoredText = (expectedCount > 0 &&
                              expectedCount == runtimeEntries.count &&
                              textRestoredCount == expectedCount);
    BOOL fullyRestoredStyled = (styledExpectedCount == 0 ||
                                styledAppliedCount == styledExpectedCount);
    BOOL fullyRestoredPosition = (!needsPosition ||
                                  (expectedCount > 0 && positionAppliedCount == expectedCount));

    if (!fullyRestoredText && expectedCount > 0) {
        SpliceKit_log(@"[Captions] Persisted caption restore incomplete (text=%lu expected=%lu panelVisible=%@); keeping automatic retries active",
                      (unsigned long)textRestoredCount,
                      (unsigned long)expectedCount,
                      panelVisible ? @"YES" : @"NO");
    }
    if (!fullyRestoredStyled && styledExpectedCount > 0) {
        SpliceKit_log(@"[Captions] Persisted caption styled restore incomplete (styled=%lu expected=%lu); keeping automatic retries active",
                      (unsigned long)styledAppliedCount,
                      (unsigned long)styledExpectedCount);
    }
    if (!fullyRestoredPosition && needsPosition && expectedCount > 0) {
        SpliceKit_log(@"[Captions] Persisted caption position restore incomplete (position=%lu expected=%lu panelVisible=%@); keeping automatic retries active",
                      (unsigned long)positionAppliedCount,
                      (unsigned long)expectedCount,
                      panelVisible ? @"YES" : @"NO");
    }

    if (!fullyRestoredText || !fullyRestoredStyled || !fullyRestoredPosition) return YES;
    if (panelVisible) {
        self.lastHealedSequenceKey = sequenceKey;
    } else {
        self.lastHeadlessRestoredSequenceKey = sequenceKey;
    }
    return NO;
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

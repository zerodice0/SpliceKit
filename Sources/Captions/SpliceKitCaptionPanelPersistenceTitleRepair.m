//
//  SpliceKitCaptionPanelPersistenceTitleRepair.m
//  Repairs the text and position of caption titles persisted by earlier versions.
//

#import "SpliceKitCaptionPanelInternal.h"

@implementation SpliceKitCaptionPanel (PersistenceTitleRepair)

static BOOL SpliceKitCaption_setGeneratorAttributedTextForPersistedRepair(id generator,
                                                                          NSAttributedString *text) {
    SEL effectSel = NSSelectorFromString(@"effect");
    id effect = [generator respondsToSelector:effectSel] ? ((id (*)(id, SEL))objc_msgSend)(generator, effectSel) : nil;
    SEL setTextSel = NSSelectorFromString(@"setText:forField:");
    if (!text || ![effect respondsToSelector:setTextSel]) return NO;

    SEL wantsXMLSel = NSSelectorFromString(@"wantsXMLStyledText");
    BOOL wantsXMLStyledText = [effect respondsToSelector:wantsXMLSel] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(effect, wantsXMLSel);
    NSAttributedString *template = SpliceKitCaption_effectFieldAttributedText(effect);
    if (template.length) {
        text = SpliceKitCaption_mergeAttributedTextWithTemplate(text, [template attributesAtIndex:0 effectiveRange:NULL]);
    }
    SEL normalizeSel = NSSelectorFromString(@"_newAttributedString:forField:");
    if ([effect respondsToSelector:normalizeSel]) text = SpliceKitCaption_normalizeEffectText(effect, text);

    SEL saveSel = NSSelectorFromString(@"saveDirtyTextToEffectValues");
    if (![effect respondsToSelector:saveSel]) return NO;
    ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(effect, setTextSel, text, 0);
    SEL syncXMLSel = NSSelectorFromString(@"syncChannelStateForXMLExport");
    if (wantsXMLStyledText && [effect respondsToSelector:syncXMLSel])
        ((void (*)(id, SEL))objc_msgSend)(effect, syncXMLSel);
    ((void (*)(id, SEL))objc_msgSend)(effect, saveSel);
    return YES;
}

static BOOL SpliceKitCaption_setGeneratorTextFields(id generator, NSString *text) {
    SEL effectSel = NSSelectorFromString(@"effect");
    id effect = [generator respondsToSelector:effectSel] ? ((id (*)(id, SEL))objc_msgSend)(generator, effectSel) : nil;
    SEL countSel = NSSelectorFromString(@"textFieldCount");
    SEL setTextSel = NSSelectorFromString(@"setTextString:forField:");
    SEL saveSel = NSSelectorFromString(@"saveDirtyTextToEffectValues");
    if (![effect respondsToSelector:countSel] || ![effect respondsToSelector:setTextSel] ||
        ![effect respondsToSelector:saveSel]) return NO;

    NSUInteger fieldCount = ((NSUInteger (*)(id, SEL))objc_msgSend)(effect, countSel);
    if (fieldCount == 0) return NO;
    for (NSUInteger i = 0; i < fieldCount; i++) {
        ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(effect, setTextSel, i == 0 ? text : @"", i);
    }

    ((void (*)(id, SEL))objc_msgSend)(effect, saveSel);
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
    if ([self.legacyCaptionRepairsWithUnsavedState containsObject:sequenceKey]) return NO;

    NSDictionary *state = SpliceKit_loadSequenceState(sequence);
    NSDictionary *captions = [state[@"captions"] isKindOfClass:[NSDictionary class]] ? state[@"captions"] : nil;
    NSArray *runtimeEntries = [captions[@"generatedRuntimeEntries"] isKindOfClass:[NSArray class]]
        ? captions[@"generatedRuntimeEntries"] : nil;
    NSDictionary *styleDict = [captions[@"generatedStyle"] isKindOfClass:[NSDictionary class]]
        ? captions[@"generatedStyle"] : nil;
    if (runtimeEntries.count == 0 || !styleDict) return NO;

    // Restore headlessly too: titles from earlier versions did not save their
    // Motion position in the project.
    SpliceKitCaptionStyle *generatedStyle = [SpliceKitCaptionStyle fromDictionary:styleDict error:NULL];
    [self detectTimelineProperties];
    CGFloat yOffset = [self yOffsetForStyle:generatedStyle];
    BOOL needsPosition = (generatedStyle.position != SpliceKitCaptionPositionCenter || generatedStyle.customYOffset != 0);

    NSArray *titles = SpliceKitCaption_collectTitlesForPersistedStorylines(sequence);
    NSUInteger titleCount = titles.count;
    if (titleCount == 0) return YES;
    NSString *error = SpliceKit_performTimelineEdit(@"Repair Caption Titles",
        ^NSString *(__unused id timeline, id currentSequence, __unused id root) {
            if (currentSequence != sequence) return @"The active project changed before caption repair";
            if (runtimeEntries.count < titleCount) return @"Missing saved text for one or more caption titles";
            for (NSUInteger i = 0; i < titleCount; i++) {
                id title = titles[i];
                NSDictionary *entry = runtimeEntries[i];
                if (![entry isKindOfClass:[NSDictionary class]]) return @"Invalid saved caption title";
                NSString *text = SpliceKit_jsonString(entry[@"text"]);
                NSArray *displayWords = [entry[@"words"] isKindOfClass:[NSArray class]] ? entry[@"words"] : nil;
                NSNumber *activeWordIndex = SpliceKit_jsonNumber(entry[@"activeWordIndex"]);
                BOOL canHighlight = activeWordIndex && activeWordIndex.doubleValue >= 0 &&
                    activeWordIndex.doubleValue < displayWords.count;
                for (id word in displayWords) {
                    if (!SpliceKit_jsonString(word)) { canHighlight = NO; break; }
                }

                BOOL restoredText;
                if (canHighlight) {
                    NSAttributedString *highlighted = SpliceKitCaption_makeHighlightedGeneratorAttributedStringFromWords(
                        displayWords, activeWordIndex.unsignedIntegerValue, generatedStyle);
                    restoredText = SpliceKitCaption_setGeneratorAttributedTextForPersistedRepair(title, highlighted);
                } else {
                    restoredText = text.length > 0 && SpliceKitCaption_setGeneratorTextFields(title, text);
                }
                if (!restoredText) return @"Could not save the restored caption text";
                if (needsPosition && !SpliceKitCaption_applyGeneratorPositionYOffset(title, yOffset, YES))
                    return @"Could not save the restored caption position";
            }
            return nil;
        });
    if (error) {
        SpliceKit_log(@"[Captions] Could not repair persisted titles: %@", error);
        return YES;
    }

    // Keep a failed sidecar write from causing another committed repair this session.
    if (!self.legacyCaptionRepairsWithUnsavedState) self.legacyCaptionRepairsWithUnsavedState = [NSMutableSet set];
    [self.legacyCaptionRepairsWithUnsavedState addObject:sequenceKey];
    NSMutableDictionary *updatedState = [(SpliceKit_loadSequenceState(sequence) ?: state) mutableCopy];
    NSDictionary *latestCaptions = updatedState[@"captions"];
    if ([latestCaptions isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *updatedCaptions = [latestCaptions mutableCopy];
        SpliceKitCaption_removeLegacyGeneratedState(updatedCaptions);
        updatedState[@"captions"] = updatedCaptions;
        NSError *saveError = nil;
        if (SpliceKit_saveSequenceState(sequence, updatedState, &saveError)) {
            [self.legacyCaptionRepairsWithUnsavedState removeObject:sequenceKey];
        } else {
            SpliceKit_log(@"[Captions] Could not clear legacy caption state: %@", saveError.localizedDescription);
        }
    }
    SpliceKit_log(@"[Captions] Repaired %lu persisted caption titles", (unsigned long)titleCount);
    return NO;
}

@end

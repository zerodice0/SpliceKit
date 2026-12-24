//
//  SpliceKitCaptionPanelTimeline.m
//  Plans styled titles and generates title storylines or native captions on the timeline.
//

#import "SpliceKitCaptionPanelInternal.h"

@implementation SpliceKitCaptionPanel (Timeline)

- (NSArray<NSDictionary *> *)runtimeEntriesForStyle:(SpliceKitCaptionStyle *)style {
    SpliceKitCaptionStyle *s = style ?: self.style;
    BOOL useWordHighlightRuntime = (s.wordByWordHighlight && s.highlightColor != nil);
    NSMutableArray<NSDictionary *> *runtimeEntries = [NSMutableArray array];

    for (NSUInteger segIndex = 0; segIndex < self.mutableSegments.count; segIndex++) {
        SpliceKitCaptionSegment *seg = self.mutableSegments[segIndex];
        NSString *segmentText = s.allCaps ? [seg.text uppercaseString] : seg.text;
        NSString *trimmed = [segmentText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length == 0) continue;

        if (useWordHighlightRuntime && seg.words.count > 0) {
            NSMutableArray<NSString *> *displayWords = [NSMutableArray arrayWithCapacity:seg.words.count];
            for (SpliceKitTranscriptWord *sourceWord in seg.words) {
                NSString *wordText = sourceWord.text ?: @"";
                if (s.allCaps) wordText = [wordText uppercaseString];
                [displayWords addObject:wordText];
            }

            for (NSUInteger wordIndex = 0; wordIndex < seg.words.count; wordIndex++) {
                SpliceKitTranscriptWord *word = seg.words[wordIndex];
                double titleStart = word.startTime;
                double titleEnd = (wordIndex + 1 < seg.words.count) ? seg.words[wordIndex + 1].startTime : seg.endTime;
                double frameDuration = [self captionFrameDurationSeconds];
                if (!isfinite(titleEnd) || titleEnd <= titleStart) {
                    titleEnd = titleStart + frameDuration;
                }
                double titleDuration = MAX(titleEnd - titleStart, frameDuration);
                [runtimeEntries addObject:@{
                    @"segmentIndex": @(segIndex),
                    @"activeWordIndex": @(wordIndex),
                    @"words": displayWords,
                    @"text": trimmed,
                    @"startTime": @(titleStart),
                    @"endTime": @(titleEnd),
                    @"duration": @(titleDuration),
                    @"mode": @"wordHighlight",
                }];
            }
        } else {
            [runtimeEntries addObject:@{
                @"segmentIndex": @(segIndex),
                @"text": trimmed,
                @"startTime": @(seg.startTime),
                @"endTime": @(seg.endTime),
                @"duration": @(MAX(seg.endTime - seg.startTime, seg.duration)),
                @"mode": @"segment",
            }];
        }
    }

    return runtimeEntries;
}

- (CGFloat)yOffsetForStyle:(SpliceKitCaptionStyle *)style {
    SpliceKitCaptionStyle *resolvedStyle = style ?: self.style;
    switch (resolvedStyle.position) {
        case SpliceKitCaptionPositionBottom: return -(self.videoHeight * 0.32);
        case SpliceKitCaptionPositionCenter: return 0;
        case SpliceKitCaptionPositionTop: return (self.videoHeight * 0.32);
        case SpliceKitCaptionPositionCustom: return resolvedStyle.customYOffset;
    }
    return 0;
}

- (CGFloat)yOffsetForPosition {
    return [self yOffsetForStyle:self.style];
}

#pragma mark - Caption Generation
- (NSDictionary *)generateCaptions {
    [self ensurePersistedStateLoaded];

    SpliceKit_log(@"[Captions] generateCaptions called. Words: %lu, Segments: %lu",
                  (unsigned long)self.mutableWords.count, (unsigned long)self.mutableSegments.count);

    // Auto-transcribe if no words yet
    if (self.mutableWords.count == 0) {
        SpliceKit_log(@"[Captions] Auto-transcribing timeline...");
        if (self.panel) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.statusLabel.stringValue = @"Transcribing timeline...";
            });
        }

        // Run Parakeet transcription synchronously (we're already off main thread)
        [self performCaptionTranscription];

        // Check if transcription produced results
        if (self.status == SpliceKitCaptionStatusError) {
            return @{@"error": self.errorMessage ?: @"Transcription failed"};
        }
    }

    if (self.mutableWords.count == 0) {
        self.status = SpliceKitCaptionStatusError;
        self.errorMessage = @"No words — transcription produced no results";
        self.lastGenerateResult = @{@"status": @"error", @"error": self.errorMessage};
        return @{@"error": @"No words — transcription produced no results"};
    }

    self.status = SpliceKitCaptionStatusGenerating;
    self.errorMessage = nil;
    self.lastGenerateResult = nil;
    if (self.panel) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.statusLabel.stringValue = @"Generating captions...";
            self.generateButton.enabled = NO;
        });
    }

    [self regroupSegments];
    if (self.mutableSegments.count == 0) {
        self.status = SpliceKitCaptionStatusError;
        self.errorMessage = @"No segments after grouping — check word timings";
        self.lastGenerateResult = @{@"status": @"error", @"error": self.errorMessage};
        return @{@"error": @"No segments after grouping — check word timings"};
    }
    [self detectTimelineProperties];

    SpliceKitCaptionStyle *s = self.style;
    double totalDuration = 0;
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        if (seg.endTime > totalDuration) totalDuration = seg.endTime;
    }
    totalDuration += 1.0;

    // Export one title per segment, independently of timeline insertion.
    int titleCount = 0, tsCounter = 1;
    NSMutableString *xml = [self buildFCPXMLHeader:@"SpliceKit Captions"
                                     totalDuration:totalDuration
                                        titleCount:&titleCount
                                         tsCounter:&tsCounter];

    // Flat spine with absolute title offsets.
    // No gap containers, no spacer clips, no lanes — just titles directly in the spine.
    for (SpliceKitCaptionSegment *seg in self.mutableSegments) {
        [xml appendString:[self segmentTitleXMLForSegment:seg
                                                tsCounter:&tsCounter
                                                   indent:@"        "
                                                     lane:nil]];
        titleCount++;
    }

    [self appendFCPXMLFooter:xml];

    // Save segment-level FCPXML
    NSString *xmlPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_captions.fcpxml"];
    [xml writeToFile:xmlPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    SpliceKit_log(@"[Captions] Generated segment-level FCPXML: %d titles → %@", titleCount, xmlPath);

    // Also save word-level FCPXML to disk if highlight mode is on (for future use / manual import)
    NSString *wordLevelPath = nil;
    if (s.wordByWordHighlight && s.highlightColor) {
        wordLevelPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_captions_wordlevel.fcpxml"];
        NSString *wordXml = [self buildWordLevelFCPXML];
        if (wordXml) {
            [wordXml writeToFile:wordLevelPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            SpliceKit_log(@"[Captions] Word-level FCPXML saved to %@", wordLevelPath);
        }
    }

    // Store segment-level FCPXML for export/debug
    self.generatedFCPXML = xml;

    NSDictionary *directResult = [self addCaptionTitlesDirectlyToTimeline];
    BOOL directOK = (directResult[@"error"] == nil);
    NSUInteger insertedCount = directResult[@"insertedCount"]
        ? [directResult[@"insertedCount"] unsignedIntegerValue]
        : 0;
    NSUInteger removedExistingCaptionCollections = directResult[@"removedExistingCaptionCollections"]
        ? [directResult[@"removedExistingCaptionCollections"] unsignedIntegerValue]
        : 0;
    BOOL generatedWordLevelTitles = (insertedCount > (NSUInteger)titleCount &&
                                     insertedCount == self.mutableWords.count &&
                                     self.mutableWords.count > self.mutableSegments.count);
    NSString *successMsg = nil;
    if (generatedWordLevelTitles) {
        successMsg = [NSString stringWithFormat:@"Added %lu word-level captions from %d grouped segments",
                      (unsigned long)insertedCount, titleCount];
    } else {
        successMsg = insertedCount == (NSUInteger)titleCount
            ? [NSString stringWithFormat:@"Added %lu captions to timeline", (unsigned long)insertedCount]
            : [NSString stringWithFormat:@"Added %lu of %d captions to timeline",
                (unsigned long)insertedCount, titleCount];
    }
    if (removedExistingCaptionCollections > 0) {
        if (generatedWordLevelTitles) {
            successMsg = [NSString stringWithFormat:
                @"Replaced previous captions and added %lu word-level captions from %d grouped segments",
                (unsigned long)insertedCount, titleCount];
        } else {
            successMsg = insertedCount == (NSUInteger)titleCount
                ? [NSString stringWithFormat:@"Replaced previous captions and added %lu captions to timeline",
                    (unsigned long)insertedCount]
                : [NSString stringWithFormat:@"Replaced previous captions and added %lu of %d captions to timeline",
                    (unsigned long)insertedCount, titleCount];
        }
    }
    NSString *statusMsg = directOK
        ? successMsg
        : [NSString stringWithFormat:@"Caption insert failed — %@",
            directResult[@"error"] ?: [NSString stringWithFormat:@"FCPXML exported to %@", xmlPath]];
    self.status = directOK ? SpliceKitCaptionStatusReady : SpliceKitCaptionStatusError;
    self.errorMessage = directOK ? nil : (directResult[@"error"] ?: @"Caption insert failed");
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateUIAfterGenerate:directOK message:statusMsg];
    });

    [[NSNotificationCenter defaultCenter] postNotificationName:SpliceKitCaptionDidGenerateNotification object:self];

    NSMutableDictionary *result = [@{
        @"status": directOK ? @"ok" : @"error",
        @"titleCount": @(titleCount),
        @"segmentCount": @(self.mutableSegments.count),
        @"wordCount": @(self.mutableWords.count),
        @"fcpxmlPath": xmlPath,
        @"message": statusMsg,
        @"importMethod": directOK ? @"directRuntime" : @"fcpxmlFallback",
    } mutableCopy];
    if (wordLevelPath) result[@"wordLevelFcpxmlPath"] = wordLevelPath;
    if (directResult[@"insertedCount"]) result[@"insertedCount"] = directResult[@"insertedCount"];
    if (directResult[@"warnings"]) result[@"warnings"] = directResult[@"warnings"];
    if (directResult[@"warning"]) result[@"warning"] = directResult[@"warning"];
    if (directResult[@"verification"]) result[@"verification"] = directResult[@"verification"];
    if (directResult[@"verificationWarning"]) result[@"verificationWarning"] = directResult[@"verificationWarning"];
    if (directResult[@"removedExistingCaptionCollections"]) {
        result[@"removedExistingCaptionCollections"] = directResult[@"removedExistingCaptionCollections"];
    }
    if (directResult[@"textAppliedCount"]) result[@"textAppliedCount"] = directResult[@"textAppliedCount"];
    if (directResult[@"positionApplied"]) result[@"positionApplied"] = directResult[@"positionApplied"];
    if (directResult[@"positionY"]) result[@"positionY"] = directResult[@"positionY"];
    if (!directOK && directResult[@"error"]) result[@"error"] = directResult[@"error"];
    self.lastGenerateResult = [result copy];
    if (directOK && insertedCount > 0) {
        [self persistGeneratedCaptionState];
    }
    return result;
}

- (void)updateUIAfterGenerate:(BOOL)success message:(NSString *)message {
    if (!self.panel) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.generateButton.enabled = YES;
        self.statusLabel.stringValue = message ?: @"Done";
    });
}

#pragma mark - Native Caption Generation (FFAnchoredCaption)
- (NSDictionary *)generateNativeCaptions:(NSString *)language format:(NSString *)format {
    if (self.mutableWords.count == 0) {
        return @{@"error": @"No words — transcribe the timeline first"};
    }

    [self regroupSegments];
    if (self.mutableSegments.count == 0) {
        return @{@"error": @"No segments after grouping — check word timings"};
    }
    [self detectTimelineProperties];

    NSString *lang = language ?: @"en";
    NSString *requestedFormat = format ?: @"ITT";
    NSString *nativeFormat = SpliceKit_captionFormatName(requestedFormat);
    if (!nativeFormat) {
        return @{@"error": [NSString stringWithFormat:@"Unsupported caption format '%@'. Supported formats: ITT, SRT, CEA608",
                            requestedFormat]};
    }

    NSArray<SpliceKitCaptionSegment *> *segments = self.mutableSegments;
    NSUInteger firstCaption = [segments indexOfObjectPassingTest:^BOOL(SpliceKitCaptionSegment *seg,
                                                                       __unused NSUInteger index, __unused BOOL *stop) {
        return seg.text.length > 0;
    }];
    if (firstCaption == NSNotFound) return @{@"error": @"No non-empty caption segments to insert"};

    int fdN = self.fdNum, fdD = self.fdDen;
    BOOL allCaps = self.style.allCaps;
    __block NSUInteger captionCount = 0;
    NSString *error = SpliceKit_performTimelineEdit(@"Add Captions", ^NSString *(__unused id timeline, id sequence, id root) {
        for (NSUInteger i = firstCaption; i < segments.count; i++) {
            SpliceKitCaptionSegment *seg = segments[i];
            NSString *text = allCaps ? [seg.text uppercaseString] : seg.text;
            if (text.length == 0) continue;

            long long startFrames = SpliceKitCaption_durationFrames(seg.startTime, fdN, fdD);
            long long durationFrames = SpliceKitCaption_durationFrames(MAX(seg.duration, 0.04), fdN, fdD);
            NSString *captionError = SpliceKit_addCaption(sequence, root, text,
                CMTimeMake(startFrames * fdN, fdD), CMTimeMake(durationFrames * fdN, fdD), nativeFormat, lang);
            if (captionError) return captionError;
            captionCount++;
        }
        return nil;
    });
    if (error) return @{@"error": error};

    return @{
        @"status": @"ok",
        @"captionCount": @(captionCount),
        @"segmentCount": @(segments.count),
        @"wordCount": @(self.mutableWords.count),
        @"language": lang,
        @"format": nativeFormat,
        @"grouping": @[@"words", @"sentence", @"time", @"chars", @"social"][(NSUInteger)MIN(self.groupingMode, 4)],
    };
}

@end

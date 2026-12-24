//
//  SpliceKitCaptionPanelTimeline.m
//  Plans styled titles and generates title storylines or native captions on the timeline.
//

#import "SpliceKitCaptionPanelInternal.h"

@interface SpliceKitCaptionXML (RuntimeEntries)
- (NSArray<NSDictionary *> *)runtimeEntries;
@end

@implementation SpliceKitCaptionXML (RuntimeEntries)

- (NSArray<NSDictionary *> *)runtimeEntries {
    SpliceKitCaptionStyle *s = self.style;
    BOOL useWordHighlightRuntime = (s.wordByWordHighlight && s.highlightColor != nil);
    NSMutableArray<NSDictionary *> *runtimeEntries = [NSMutableArray array];
    double frameDuration = (double)self.fdNum / self.fdDen;

    for (SpliceKitCaptionSegment *seg in self.segments) {
        NSUInteger segIndex = seg.segmentIndex;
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

@end

@implementation SpliceKitCaptionPanel (Timeline)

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

#pragma mark - Caption Generation
- (void)failCaptionGeneration:(NSString *)error {
    self.status = SpliceKitCaptionStatusError;
    self.errorMessage = error;
    self.lastGenerateResult = @{@"status": @"error", @"error": error};
    self.generateButton.enabled = YES;
    self.transcribeButton.enabled = YES;
    self.statusLabel.stringValue = [NSString stringWithFormat:@"Error: %@", error];
    SpliceKit_log(@"[Captions] Generation failed: %@", error);
}

- (void)finishCaptionGenerationWithResult:(NSDictionary *)directResult
                                      xml:(NSString *)xml path:(NSString *)xmlPath wordPath:(NSString *)wordPath
                             segmentCount:(NSUInteger)segmentCount wordCount:(NSUInteger)wordCount {
    BOOL success = directResult[@"error"] == nil;
    NSUInteger insertedCount = [directResult[@"insertedCount"] unsignedIntegerValue];
    BOOL replaced = [directResult[@"removedExistingCaptionCollections"] unsignedIntegerValue] > 0;
    NSString *prefix = replaced ? @"Replaced previous captions and added" : @"Added";
    NSString *message;
    if (!success) {
        message = [NSString stringWithFormat:@"Caption insert failed — %@", directResult[@"error"]];
    } else if (insertedCount == wordCount && wordCount > segmentCount) {
        message = [NSString stringWithFormat:@"%@ %lu word-level captions from %lu grouped segments",
            prefix, (unsigned long)insertedCount, (unsigned long)segmentCount];
    } else if (insertedCount == segmentCount) {
        message = [NSString stringWithFormat:@"%@ %lu captions to timeline", prefix, (unsigned long)insertedCount];
    } else {
        message = [NSString stringWithFormat:@"%@ %lu of %lu captions to timeline",
            prefix, (unsigned long)insertedCount, (unsigned long)segmentCount];
    }

    NSMutableDictionary *result = [directResult mutableCopy];
    result[@"status"] = success ? @"ok" : @"error";
    result[@"titleCount"] = @(segmentCount);
    result[@"segmentCount"] = @(segmentCount);
    result[@"wordCount"] = @(wordCount);
    result[@"fcpxmlPath"] = xmlPath;
    result[@"wordLevelFcpxmlPath"] = wordPath;
    result[@"message"] = message;
    result[@"importMethod"] = success ? @"directRuntime" : @"fcpxmlFallback";

    self.generatedFCPXML = xml;
    self.status = success ? SpliceKitCaptionStatusReady : SpliceKitCaptionStatusError;
    self.errorMessage = directResult[@"error"];
    self.lastGenerateResult = result;
    self.generateButton.enabled = YES;
    self.transcribeButton.enabled = YES;
    self.statusLabel.stringValue = message;
    if (success && insertedCount > 0) [self persistGeneratedCaptionState];
    [[NSNotificationCenter defaultCenter] postNotificationName:SpliceKitCaptionDidGenerateNotification object:self];
    SpliceKit_log(@"[Captions] Generate result: %@", result);
}

- (void)generateCaptionsForSequence:(id)sequence {
    @try {
        if (SpliceKitCaption_currentSequence() != sequence) {
            [self failCaptionGeneration:@"The active project changed during caption generation"];
            return;
        }
        if (self.captionWords.count == 0) {
            [self failCaptionGeneration:@"No words — transcription produced no results"];
            return;
        }
        self.status = SpliceKitCaptionStatusGenerating;
        self.statusLabel.stringValue = @"Generating captions...";
        [self detectTimelineProperties];
        [self regroupSegments];
        if (self.captionSegments.count == 0) {
            [self failCaptionGeneration:@"No segments after grouping — check word timings"];
            return;
        }

        SpliceKitCaptionXML *snapshot = [[SpliceKitCaptionXML alloc] init];
        snapshot.style = [self.style copy];
        snapshot.segments = self.captionSegments;
        snapshot.fdNum = self.fdNum;
        snapshot.fdDen = self.fdDen;
        snapshot.frameRate = self.frameRate;
        snapshot.videoWidth = self.videoWidth;
        snapshot.videoHeight = self.videoHeight;
        CMTime frame = CMTimeMake(snapshot.fdNum, snapshot.fdDen);
        CGFloat yOffset = [self yOffsetForStyle:snapshot.style];
        NSUInteger wordCount = self.captionWords.count;

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @try {
                NSArray *entries = [snapshot runtimeEntries];
                NSString *dir = NSTemporaryDirectory();
                NSString *xml = [snapshot buildSegmentFCPXML];
                NSString *xmlPath = [dir stringByAppendingPathComponent:@"splicekit_captions.fcpxml"];
                NSError *writeError = nil;
                BOOL written = [xml writeToFile:xmlPath atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
                NSString *wordPath = nil;
                if (written && snapshot.style.wordByWordHighlight && snapshot.style.highlightColor) {
                    wordPath = [dir stringByAppendingPathComponent:@"splicekit_captions_wordlevel.fcpxml"];
                    written = [[snapshot buildWordLevelFCPXML] writeToFile:wordPath
                                          atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
                }
                if (!written) {
                    NSString *message = writeError.localizedDescription ?: @"Could not write caption FCPXML";
                    SpliceKit_executeOnMainThreadAsync(^{ [self failCaptionGeneration:message]; });
                    return;
                }

                SpliceKit_executeOnMainThreadAsync(^{
                    @try {
                        if (SpliceKitCaption_currentSequence() != sequence) {
                            [self failCaptionGeneration:@"The active project changed during caption generation"];
                            return;
                        }
                        NSDictionary *result = [self addCaptionTitlesWithEntries:entries
                                                    style:snapshot.style frame:frame yOffset:yOffset];
                        [self finishCaptionGenerationWithResult:result xml:xml path:xmlPath wordPath:wordPath
                                                    segmentCount:snapshot.segments.count wordCount:wordCount];
                    } @catch (NSException *e) {
                        [self failCaptionGeneration:e.reason ?: @"Caption generation failed"];
                    }
                });
            } @catch (NSException *e) {
                NSString *error = e.reason ?: @"Caption export failed";
                SpliceKit_executeOnMainThreadAsync(^{ [self failCaptionGeneration:error]; });
            }
        });
    } @catch (NSException *e) {
        [self failCaptionGeneration:e.reason ?: @"Caption generation failed"];
    }
}

- (NSString *)startCaptionGenerationWithMaxWords:(NSNumber *)maxWords {
    if (self.status == SpliceKitCaptionStatusTranscribing || self.status == SpliceKitCaptionStatusGenerating)
        return @"Caption work is already in progress";
    @try {
        [self ensurePersistedStateLoaded];
        if (maxWords) self.maxWordsPerSegment = maxWords.unsignedIntegerValue;
        id sequence = SpliceKitCaption_currentSequence();
        self.errorMessage = nil;
        self.lastGenerateResult = nil;
        self.generateButton.enabled = NO;
        self.transcribeButton.enabled = NO;
        if (!sequence) {
            [self failCaptionGeneration:@"No active timeline. Open a project first."];
        } else if (self.captionWords.count == 0) {
            [self runCaptionTranscriptionForSequence:sequence completion:^(NSString *error) {
                if (error) [self failCaptionGeneration:error];
                else [self generateCaptionsForSequence:sequence];
            }];
        } else {
            [self generateCaptionsForSequence:sequence];
        }
    } @catch (NSException *e) {
        [self failCaptionGeneration:e.reason ?: @"Caption generation failed"];
    }
    return nil;
}

#pragma mark - Native Caption Generation (FFAnchoredCaption)
- (NSDictionary *)generateNativeCaptions:(NSString *)language format:(NSString *)format {
    if (self.captionWords.count == 0) {
        return @{@"error": @"No words — transcribe the timeline first"};
    }

    [self regroupSegments];
    if (self.captionSegments.count == 0) {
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

    NSArray<SpliceKitCaptionSegment *> *segments = self.captionSegments;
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
        @"wordCount": @(self.captionWords.count),
        @"language": lang,
        @"format": nativeFormat,
        @"grouping": @[@"words", @"sentence", @"time", @"chars", @"social"][(NSUInteger)MIN(self.groupingMode, 4)],
    };
}

@end

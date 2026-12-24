//
//  SpliceKitTranscriptPanelSearch.m
//  Handles panel controls, transcript filters, search highlighting, and result navigation.
//

#import "SpliceKitTranscriptPanelInternal.h"

@implementation SpliceKitTranscriptPanel (Search)

#pragma mark - Button Actions
- (void)refreshClicked:(id)sender {
    [self transcribeTimeline];
}

- (void)engineChanged:(id)sender {
    NSString *selected = self.enginePopup.titleOfSelectedItem;
    if ([selected isEqualToString:@"Apple Speech"]) {
        self.engine = SpliceKitTranscriptEngineAppleSpeech;
        SpliceKit_log(@"[Transcript] Engine switched to Apple Speech (SFSpeechRecognizer)");
    } else if ([selected hasPrefix:@"Parakeet"]) {
        self.engine = SpliceKitTranscriptEngineParakeet;
        if ([selected isEqualToString:@"Parakeet v2"]) {
            self.parakeetModelVersion = @"v2";
            SpliceKit_log(@"[Transcript] Engine switched to Parakeet v2 (English-optimized)");
        } else {
            self.parakeetModelVersion = @"v3";
            SpliceKit_log(@"[Transcript] Engine switched to Parakeet v3 (Multilingual)");
        }
    } else {
        self.engine = SpliceKitTranscriptEngineFCPNative;
        SpliceKit_log(@"[Transcript] Engine switched to FCP Native (AASpeechAnalyzer)");
    }
    [self updateSpeakerCheckboxState];
}

- (void)speakerDetectionToggled:(id)sender {
    self.speakerDetectionEnabled = (self.speakerDetectionCheckbox.state == NSControlStateValueOn);
    SpliceKit_log(@"[Transcript] Speaker detection %@", self.speakerDetectionEnabled ? @"enabled" : @"disabled");
}

- (void)updateSpeakerCheckboxState {
    BOOL macOS26 = SpliceKitTranscript_isSpeakerDiarizationAvailable();
    BOOL isAppleSpeech = (self.engine == SpliceKitTranscriptEngineAppleSpeech);
    BOOL isParakeet = (self.engine == SpliceKitTranscriptEngineParakeet);

    if (isParakeet) {
        // Parakeet has built-in diarization via FluidAudio — always available
        self.speakerDetectionCheckbox.enabled = YES;
        self.speakerDetectionCheckbox.state = NSControlStateValueOn;
        self.speakerDetectionEnabled = YES;
        self.speakerDetectionCheckbox.toolTip = @"Detect different speakers (FluidAudio diarization)";
    } else if (isAppleSpeech && macOS26) {
        self.speakerDetectionCheckbox.enabled = YES;
        self.speakerDetectionCheckbox.state = NSControlStateValueOn;
        self.speakerDetectionEnabled = YES;
        self.speakerDetectionCheckbox.toolTip = @"Detect different speakers (macOS 26+)";
    } else if (isAppleSpeech) {
        self.speakerDetectionCheckbox.enabled = NO;
        self.speakerDetectionCheckbox.state = NSControlStateValueOff;
        self.speakerDetectionEnabled = NO;
        self.speakerDetectionCheckbox.toolTip = @"Speaker detection requires macOS 26 or later";
    } else {
        // FCP Native: no diarization
        self.speakerDetectionCheckbox.enabled = NO;
        self.speakerDetectionCheckbox.state = NSControlStateValueOff;
        self.speakerDetectionEnabled = NO;
        self.speakerDetectionCheckbox.toolTip = @"Speaker detection not available with FCP Native engine";
    }
}

- (void)filterChanged:(id)sender {
    NSString *selected = self.filterPopup.titleOfSelectedItem;
    if ([selected isEqualToString:@"Pauses"]) {
        self.currentFilter = @"pauses";
        self.searchField.stringValue = @"";
        self.currentSearchQuery = @"";
    } else if ([selected isEqualToString:@"Low Confidence"]) {
        self.currentFilter = @"lowConfidence";
        self.searchField.stringValue = @"";
        self.currentSearchQuery = @"";
    } else {
        self.currentFilter = @"all";
    }
    [self performSearchHighlighting];
}

- (void)deleteResultsClicked:(id)sender {
    if (self.searchResultRanges.count == 0) return;

    // If filter is pauses, delete all silences
    if ([self.currentFilter isEqualToString:@"pauses"]) {
        [self deleteSilencesClicked:sender];
        return;
    }

    NSMutableArray<NSValue *> *wordRuns = [NSMutableArray array];
    @synchronized (self.mutableWords) {
        NSMutableIndexSet *indices = [NSMutableIndexSet indexSet];
        for (NSValue *value in self.searchResultRanges) {
            NSRange match = value.rangeValue;
            NSUInteger i = SpliceKitTranscript_lowerBoundChar(self.mutableWords, match.location, NO);
            for (; i < self.mutableWords.count; i++) {
                NSRange range = self.mutableWords[i].textRange;
                if (range.location >= NSMaxRange(match)) break;
                if (range.length) [indices addIndex:i];
            }
        }
        [indices enumerateRangesUsingBlock:^(NSRange range, BOOL *stop) {
            [wordRuns addObject:[NSValue valueWithRange:range]];
        }];
    }
    if (wordRuns.count == 0) return;

    NSDictionary *result = [self deleteWordRuns:wordRuns];
    if (result[@"error"] || result[@"lastError"]) {
        [self updateStatusUI:result[@"error"] ?: result[@"lastError"]];
    }
}

- (void)deleteSilencesClicked:(id)sender {
    [self deleteAllSilences];
}

- (void)prevResultClicked:(id)sender {
    if (self.searchResultRanges.count == 0) return;
    NSInteger previous = self.currentSearchIndex--;
    if (self.currentSearchIndex < 0) {
        self.currentSearchIndex = (NSInteger)self.searchResultRanges.count - 1;
    }
    [self scrollToCurrentSearchResultFromIndex:previous];
}

- (void)nextResultClicked:(id)sender {
    if (self.searchResultRanges.count == 0) return;
    NSInteger previous = self.currentSearchIndex++;
    if (self.currentSearchIndex >= (NSInteger)self.searchResultRanges.count) {
        self.currentSearchIndex = 0;
    }
    [self scrollToCurrentSearchResultFromIndex:previous];
}

- (void)performSearchHighlighting {
    NSTextStorage *storage = self.textView.textStorage;
    NSLayoutManager *layout = self.textView.layoutManager;
    NSUInteger length = storage.length;
    if (self.searchResultRanges.count && length) {
        [layout removeTemporaryAttribute:NSBackgroundColorAttributeName forCharacterRange:NSMakeRange(0, length)];
    }
    [self.searchResultRanges removeAllObjects];
    self.currentSearchIndex = -1;
    if (length == 0) {
        [self updateSearchResultsUI];
        return;
    }

    NSString *query = self.currentSearchQuery;
    BOOL filterPauses = [self.currentFilter isEqualToString:@"pauses"];
    BOOL filterLowConf = [self.currentFilter isEqualToString:@"lowConfidence"];

    if (filterPauses) {
        // Highlight all silence markers
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            if (silence.textRange.length && NSMaxRange(silence.textRange) <= length) {
                [self.searchResultRanges addObject:[NSValue valueWithRange:silence.textRange]];
            }
        }
    } else if (filterLowConf) {
        // Highlight low confidence words
        @synchronized (self.mutableWords) {
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                if (word.confidence < 0.5 && word.textRange.length && NSMaxRange(word.textRange) <= length) {
                    [self.searchResultRanges addObject:[NSValue valueWithRange:word.textRange]];
                }
            }
        }
    } else if (query.length > 0) {
        // Text search
        NSString *text = [storage string];
        NSRange searchRange = NSMakeRange(0, text.length);
        NSStringCompareOptions options = NSCaseInsensitiveSearch;

        while (searchRange.location < text.length) {
            NSRange foundRange = [text rangeOfString:query options:options range:searchRange];
            if (foundRange.location == NSNotFound) break;

            [self.searchResultRanges addObject:[NSValue valueWithRange:foundRange]];
            searchRange.location = NSMaxRange(foundRange);
            searchRange.length = text.length - searchRange.location;
        }
    }

    if (self.searchResultRanges.count == 0) {
        [self updateSearchResultsUI];
        return;
    }

    NSRange playhead = self.lastPlayheadHighlightRange;
    if (playhead.location != NSNotFound && NSMaxRange(playhead) <= length) {
        self.suppressTextViewCallbacks = YES;
        [storage removeAttribute:NSBackgroundColorAttributeName range:playhead];
        self.suppressTextViewCallbacks = NO;
        self.lastPlayheadHighlightRange = NSMakeRange(NSNotFound, 0);
    }

    NSColor *color = [NSColor colorWithCalibratedRed:0.9 green:0.7 blue:0.2 alpha:0.4];
    for (NSUInteger i = 1; i < self.searchResultRanges.count; i++) {
        [layout addTemporaryAttribute:NSBackgroundColorAttributeName value:color
                     forCharacterRange:self.searchResultRanges[i].rangeValue];
    }
    self.currentSearchIndex = 0;
    [self scrollToCurrentSearchResultFromIndex:-1];
}

- (void)scrollToCurrentSearchResultFromIndex:(NSInteger)previous {
    if (self.currentSearchIndex < 0 || self.currentSearchIndex >= (NSInteger)self.searchResultRanges.count) return;
    NSUInteger length = self.textView.textStorage.length;
    NSRange range = self.searchResultRanges[self.currentSearchIndex].rangeValue;
    NSLayoutManager *layout = self.textView.layoutManager;
    if (previous >= 0 && previous != self.currentSearchIndex) {
        NSRange previousRange = self.searchResultRanges[previous].rangeValue;
        if (NSMaxRange(previousRange) <= length) {
            [layout addTemporaryAttribute:NSBackgroundColorAttributeName
                                    value:[NSColor colorWithCalibratedRed:0.9 green:0.7 blue:0.2 alpha:0.4]
                        forCharacterRange:previousRange];
        }
    }
    if (NSMaxRange(range) <= length) {
        [layout addTemporaryAttribute:NSBackgroundColorAttributeName
                                value:[NSColor colorWithCalibratedRed:1.0 green:0.8 blue:0.2 alpha:0.7]
                    forCharacterRange:range];
        [self.textView scrollRangeToVisible:range];
    }
    [self updateSearchResultsUI];
}

- (void)updateSearchResultsUI {
    NSUInteger total = self.searchResultRanges.count;
    if (total > 0) {
        self.resultCountLabel.stringValue = [NSString stringWithFormat:@"%ld/%lu",
            (long)(self.currentSearchIndex + 1), (unsigned long)total];
        self.prevResultButton.enabled = YES;
        self.nextResultButton.enabled = YES;
        self.deleteResultsButton.enabled = YES;
    } else {
        self.resultCountLabel.stringValue = @"";
        self.prevResultButton.enabled = NO;
        self.nextResultButton.enabled = NO;
        self.deleteResultsButton.enabled = (self.currentSearchQuery.length > 0 ||
                                            ![self.currentFilter isEqualToString:@"all"]);
    }
}

- (NSDictionary *)searchTranscript:(NSString *)query {
    if (!SpliceKit_jsonString(query).length) return @{@"error": @"Query cannot be empty"};
    if (![NSThread isMainThread]) {
        __block NSDictionary *result = nil;
        SpliceKit_executeOnMainThread(^{ result = [self searchTranscript:query]; });
        return result ?: @{@"error": @"Search failed"};
    }
    [self ensurePersistedStateLoaded];

    NSMutableArray *results = [NSMutableArray array];

    // Check for special keywords
    if ([[query lowercaseString] isEqualToString:@"pauses"] ||
        [[query lowercaseString] isEqualToString:@"silences"]) {
        for (SpliceKitTranscriptSilence *silence in self.mutableSilences) {
            [results addObject:@{
                @"type": @"silence",
                @"startTime": @(silence.startTime),
                @"endTime": @(silence.endTime),
                @"duration": @(silence.duration),
                @"afterWordIndex": @(silence.afterWordIndex)
            }];
        }
        return @{@"query": query, @"resultCount": @(results.count), @"results": results};
    }

    // Text search through words
    @synchronized (self.mutableWords) {
        for (SpliceKitTranscriptWord *word in self.mutableWords) {
            if ([word.text rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound) {
                [results addObject:@{
                    @"type": @"word",
                    @"index": @(word.wordIndex),
                    @"text": word.text,
                    @"startTime": @(word.startTime),
                    @"endTime": @(word.endTime),
                    @"confidence": @(word.confidence),
                    @"speaker": word.speaker ?: @"Unknown"
                }];
            }
        }
    }

    self.searchField.stringValue = query;
    self.currentSearchQuery = query;
    [self performSearchHighlighting];

    return @{@"query": query, @"resultCount": @(results.count), @"results": results};
}

@end

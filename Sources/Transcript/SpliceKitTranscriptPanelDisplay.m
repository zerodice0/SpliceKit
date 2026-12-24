//
//  SpliceKitTranscriptPanelDisplay.m
//  Builds the attributed transcript, handles clicks on words and pauses, and presents the speaker rename popover.
//

#import "SpliceKitTranscriptPanelInternal.h"

#pragma mark - Timecode Formatting
NSString *SpliceKitTranscript_timecodeFromSeconds(double seconds, double fps) {
    if (fps <= 0) fps = 24;
    if (seconds < 0) seconds = 0;
    int totalFrames = (int)(seconds * fps + 0.5);
    int fpsInt = (int)(fps + 0.5);
    if (fpsInt <= 0) fpsInt = 24;
    int frames = totalFrames % fpsInt;
    int totalSecs = totalFrames / fpsInt;
    int secs = totalSecs % 60;
    int mins = (totalSecs / 60) % 60;
    int hours = totalSecs / 3600;
    return [NSString stringWithFormat:@"%02d:%02d:%02d:%02d", hours, mins, secs, frames];
}

static void SpliceKitTranscript_appendText(NSMutableAttributedString *target, NSString *text, NSDictionary *attrs) {
    NSRange range = NSMakeRange(target.length, text.length);
    if (range.length == 0) return;
    [target.mutableString appendString:text];
    [target setAttributes:attrs range:range];
}

// We attach custom attributes to spans of text in the NSTextView so we can
// figure out what the user clicked on or selected. Each word, silence marker,
// and speaker label gets tagged with its index into our data model.
static NSString *const FCPAttrItemType = @"FCPItemType";
static NSString *const FCPAttrWordIndex = @"FCPWordIndex";
static NSString *const FCPAttrSilenceIndex = @"FCPSilenceIndex";
static NSString *const FCPAttrSpeakerName = @"FCPSpeakerName";
static NSString *const FCPAttrSegmentStartIndex = @"FCPSegmentStartIndex";
static NSString *const FCPAttrSegmentEndIndex = @"FCPSegmentEndIndex";

NSUInteger SpliceKitTranscript_lowerBoundChar(NSArray<SpliceKitTranscriptWord *> *words,
                                                     NSUInteger index, BOOL insertion) {
    NSUInteger lo = 0, hi = words.count;
    while (lo < hi) {
        NSUInteger mid = lo + (hi - lo) / 2;
        NSRange range = words[mid].textRange;
        if (NSMaxRange(range) <= index && (!insertion || range.location < index)) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

@implementation SpliceKitTranscriptPanel (Display)

#pragma mark - Text View Display
- (void)rebuildTextView {
    self.suppressTextViewCallbacks = YES;
    self.lastPlayheadHighlightRange = NSMakeRange(NSNotFound, 0);

    NSTextStorage *attrStr = [[NSTextStorage alloc] init];
    NSUInteger textPos = 0;

    // Color definitions
    NSColor *normalColor = [NSColor colorWithCalibratedWhite:0.9 alpha:1.0];
    NSColor *lowConfColor = [NSColor systemOrangeColor];
    NSColor *headerSpeakerColor = [NSColor colorWithCalibratedRed:0.6 green:0.75 blue:1.0 alpha:1.0];
    NSColor *headerTimeColor = [NSColor colorWithCalibratedWhite:0.5 alpha:1.0];
    NSColor *silenceBgColor = [NSColor colorWithCalibratedWhite:0.3 alpha:1.0];
    NSColor *silenceFgColor = [NSColor colorWithCalibratedWhite:0.55 alpha:1.0];

    NSFont *normalFont = [NSFont systemFontOfSize:15];
    NSFont *headerSpeakerFont = [NSFont boldSystemFontOfSize:13];
    NSFont *headerTimeFont = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    NSFont *silenceFont = [NSFont boldSystemFontOfSize:13];

    NSDictionary *normalAttrs = @{
        NSFontAttributeName: normalFont,
        NSForegroundColorAttributeName: normalColor,
        NSCursorAttributeName: [NSCursor IBeamCursor],
        FCPAttrItemType: @"word",
    };

    NSDictionary *lowConfAttrs = @{
        NSFontAttributeName: normalFont,
        NSForegroundColorAttributeName: lowConfColor,
        NSCursorAttributeName: [NSCursor IBeamCursor],
        FCPAttrItemType: @"word",
    };

    // Keep the original array index for click handling without scanning for each marker.
    NSMutableDictionary<NSNumber *, NSNumber *> *silenceMap = [NSMutableDictionary dictionary];
    [self.mutableSilences enumerateObjectsUsingBlock:^(SpliceKitTranscriptSilence *s, NSUInteger index, BOOL *stop) {
        s.textRange = NSMakeRange(0, 0);
        silenceMap[@(s.afterWordIndex)] = @(index);
    }];

    [attrStr beginEditing];
    @synchronized (self.mutableWords) {
        self.wordTimesSearchable = YES;
        double previousStart = -INFINITY, previousEnd = -INFINITY;

        // Compute segments: group by speaker + large time gaps
        NSMutableArray *segments = [NSMutableArray array];
        NSMutableDictionary *currentSegment = nil;
        NSString *currentSpeaker = nil;

        for (NSUInteger i = 0; i < self.mutableWords.count; i++) {
            SpliceKitTranscriptWord *word = self.mutableWords[i];
            if (!(word.startTime >= previousStart && word.endTime >= previousEnd)) {
                self.wordTimesSearchable = NO;
            }
            previousStart = word.startTime;
            previousEnd = word.endTime;
            BOOL newSegment = NO;

            if (i == 0) {
                newSegment = YES;
            } else if (![word.speaker isEqualToString:currentSpeaker]) {
                // Break on speaker change
                newSegment = YES;
            }

            if (newSegment) {
                currentSegment = [NSMutableDictionary dictionaryWithDictionary:@{
                    @"speaker": word.speaker ?: @"Unknown",
                    @"startWordIndex": @(i),
                    @"startTime": @(word.startTime),
                }];
                [segments addObject:currentSegment];
                currentSpeaker = word.speaker;
            }

            currentSegment[@"endWordIndex"] = @(i);
            currentSegment[@"endTime"] = @(word.endTime);
        }

        // Build the attributed string segment by segment
        for (NSDictionary *segment in segments) {
            NSUInteger segStart = [segment[@"startWordIndex"] unsignedIntegerValue];
            NSUInteger segEnd = [segment[@"endWordIndex"] unsignedIntegerValue];
            NSString *speaker = segment[@"speaker"];
            double segStartTime = [segment[@"startTime"] doubleValue];
            double segEndTime = [segment[@"endTime"] doubleValue];

            // Add spacing before segment (except first)
            if (segStart > 0) {
                SpliceKitTranscript_appendText(attrStr, @"\n\n", @{
                    NSFontAttributeName: [NSFont systemFontOfSize:8],
                    FCPAttrItemType: @"spacer",
                });
                textPos += 2;
            }

            // ── Segment Header: "Speaker 1        00:00:00:00 - 00:00:15:19" ──
            NSString *startTC = SpliceKitTranscript_timecodeFromSeconds(segStartTime, self.frameRate);
            NSString *endTC = SpliceKitTranscript_timecodeFromSeconds(segEndTime, self.frameRate);

            // Speaker name (clickable to rename)
            SpliceKitTranscript_appendText(attrStr, speaker, @{
                NSFontAttributeName: headerSpeakerFont,
                NSForegroundColorAttributeName: headerSpeakerColor,
                NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
                NSCursorAttributeName: [NSCursor pointingHandCursor],
                FCPAttrItemType: @"speakerLabel",
                FCPAttrSpeakerName: speaker,
                FCPAttrSegmentStartIndex: @(segStart),
                FCPAttrSegmentEndIndex: @(segEnd),
            });
            textPos += speaker.length;

            // Spacer between speaker and timecode
            NSString *spacer = @"        ";
            SpliceKitTranscript_appendText(attrStr, spacer, @{
                NSFontAttributeName: headerTimeFont,
                FCPAttrItemType: @"header",
            });
            textPos += spacer.length;

            // Timecode range
            NSString *timeStr = [NSString stringWithFormat:@"%@ - %@", startTC, endTC];
            SpliceKitTranscript_appendText(attrStr, timeStr, @{
                NSFontAttributeName: headerTimeFont,
                NSForegroundColorAttributeName: headerTimeColor,
                FCPAttrItemType: @"header",
            });
            textPos += timeStr.length;

            // Newline after header
            SpliceKitTranscript_appendText(attrStr, @"\n", @{
                NSFontAttributeName: normalFont,
                FCPAttrItemType: @"header",
            });
            textPos += 1;

            // ── Words in this segment ──
            for (NSUInteger i = segStart; i <= segEnd; i++) {
                SpliceKitTranscriptWord *word = self.mutableWords[i];

                // Check for silence before this word
                if (i > 0) {
                    NSNumber *silenceIndex = silenceMap[@(i - 1)];
                    if (silenceIndex) {
                        SpliceKitTranscriptSilence *silence = self.mutableSilences[silenceIndex.unsignedIntegerValue];
                        // Insert silence marker: " [···] "
                        NSString *silenceStr = @" [\u22EF] ";

                        NSMutableDictionary *silenceAttrs = [NSMutableDictionary dictionaryWithDictionary:@{
                            NSFontAttributeName: silenceFont,
                            NSForegroundColorAttributeName: silenceFgColor,
                            NSBackgroundColorAttributeName: silenceBgColor,
                            FCPAttrItemType: @"silence",
                            FCPAttrSilenceIndex: silenceIndex,
                            NSToolTipAttributeName: [NSString stringWithFormat:@"Pause: %.1fs (%@ - %@)",
                                silence.duration,
                                SpliceKitTranscript_timecodeFromSeconds(silence.startTime, self.frameRate),
                                SpliceKitTranscript_timecodeFromSeconds(silence.endTime, self.frameRate)],
                        }];

                        silence.textRange = NSMakeRange(textPos, silenceStr.length);

                        SpliceKitTranscript_appendText(attrStr, silenceStr, silenceAttrs);
                        textPos += silenceStr.length;
                    } else if (i > segStart) {
                        // Regular space between words within the same segment
                        SpliceKitTranscript_appendText(attrStr, @" ", normalAttrs);
                        textPos += 1;
                    }
                } else if (i > segStart) {
                    SpliceKitTranscript_appendText(attrStr, @" ", normalAttrs);
                    textPos += 1;
                }

                // Word
                NSDictionary *attrs = (word.confidence < 0.5) ? lowConfAttrs : normalAttrs;
                word.textRange = NSMakeRange(textPos, word.text.length);

                NSMutableDictionary *wordAttrs = [attrs mutableCopy];
                wordAttrs[NSToolTipAttributeName] = [NSString stringWithFormat:@"%@ - %@ (%.0f%%)",
                    SpliceKitTranscript_timecodeFromSeconds(word.startTime, self.frameRate),
                    SpliceKitTranscript_timecodeFromSeconds(word.endTime, self.frameRate),
                    word.confidence * 100];
                wordAttrs[FCPAttrWordIndex] = @(i);

                SpliceKitTranscript_appendText(attrStr, word.text, wordAttrs);
                textPos += word.text.length;
            }
        }
    }

    [attrStr endEditing];
    if (self.textView) {
        NSLayoutManager *layout = self.textView.layoutManager;
        NSUInteger oldLength = self.textView.textStorage.length;
        if (self.searchResultRanges.count && oldLength) {
            [layout removeTemporaryAttribute:NSBackgroundColorAttributeName
                          forCharacterRange:NSMakeRange(0, oldLength)];
        }
        // Adopt the finished storage without copying all of its attribute runs into the live view.
        [layout replaceTextStorage:attrStr];
        self.transcriptStorage = attrStr;
        NSRange selection = self.textView.selectedRange;
        if (NSMaxRange(selection) > textPos) {
            self.textView.selectedRange = NSIntersectionRange(selection, NSMakeRange(0, textPos));
        }
    }
    self.fullText = [attrStr string];

    if (!self.suppressPersistenceWrites && self.status == SpliceKitTranscriptStatusReady) {
        [self persistTranscriptStateForCurrentSequence];
    }

    self.suppressTextViewCallbacks = NO;

    // Re-apply search highlighting if active
    if (self.searchResultRanges.count || self.currentSearchQuery.length || ![self.currentFilter isEqualToString:@"all"]) {
        [self performSearchHighlighting];
    }
}

#pragma mark - Click Handling (Jump Playhead)
- (void)handleClickAtCharIndex:(NSUInteger)charIdx {
    if (charIdx >= self.textView.textStorage.length) return;

    // Check what type of item was clicked
    NSDictionary *attrs = [self.textView.textStorage attributesAtIndex:charIdx effectiveRange:nil];
    NSString *itemType = attrs[FCPAttrItemType];

    if ([itemType isEqualToString:@"word"]) {
        if (self.status != SpliceKitTranscriptStatusReady) return;
        SpliceKitTranscriptWord *word = [self wordAtCharIndex:charIdx];
        if (!word) return;

        SpliceKit_log(@"[Transcript] Clicked word %lu: \"%@\" at %.2fs",
                      (unsigned long)word.wordIndex, word.text, word.startTime);

        [self setPlayheadToTime:word.startTime];
        [self highlightWordRange:NSMakeRange(word.wordIndex, 1)
                           color:[NSColor selectedTextBackgroundColor]];

    } else if ([itemType isEqualToString:@"speakerLabel"]) {
        NSString *currentName = attrs[FCPAttrSpeakerName];
        NSUInteger segStart = [attrs[FCPAttrSegmentStartIndex] unsignedIntegerValue];
        NSUInteger segEnd = [attrs[FCPAttrSegmentEndIndex] unsignedIntegerValue];
        if (currentName) {
            [self showSpeakerRenamePopoverForSpeaker:currentName
                                        segmentStart:segStart
                                          segmentEnd:segEnd
                                         atCharIndex:charIdx];
        }

    } else if ([itemType isEqualToString:@"silence"]) {
        NSNumber *silenceIdx = attrs[FCPAttrSilenceIndex];
        if (silenceIdx && silenceIdx.unsignedIntegerValue < self.mutableSilences.count) {
            SpliceKitTranscriptSilence *silence = self.mutableSilences[silenceIdx.unsignedIntegerValue];
            SpliceKit_log(@"[Transcript] Clicked silence at %.2fs (%.1fs duration)",
                          silence.startTime, silence.duration);
            [self setPlayheadToTime:silence.startTime];
        }
    }
}

- (SpliceKitTranscriptWord *)wordAtCharIndex:(NSUInteger)charIdx {
    @synchronized (self.mutableWords) {
        NSUInteger i = SpliceKitTranscript_lowerBoundChar(self.mutableWords, charIdx, NO);
        if (i < self.mutableWords.count) {
            SpliceKitTranscriptWord *word = self.mutableWords[i];
            if (NSLocationInRange(charIdx, word.textRange)) return word;
        }
    }
    return nil;
}

#pragma mark - Speaker Rename Popover
- (void)showSpeakerRenamePopoverForSpeaker:(NSString *)currentName
                              segmentStart:(NSUInteger)segStart
                                segmentEnd:(NSUInteger)segEnd
                               atCharIndex:(NSUInteger)charIdx {

    // Build the popover content view
    NSView *contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 280, 80)];

    // Text field for new name
    NSTextField *nameField = [[NSTextField alloc] initWithFrame:NSMakeRect(12, 44, 256, 24)];
    nameField.stringValue = currentName;
    nameField.placeholderString = @"Enter speaker name...";
    nameField.font = [NSFont systemFontOfSize:13];
    nameField.bezelStyle = NSTextFieldRoundedBezel;
    [nameField selectText:nil];
    [contentView addSubview:nameField];

    // "Rename all" checkbox
    NSButton *renameAllCheckbox = [NSButton checkboxWithTitle:
        [NSString stringWithFormat:@"Rename all \"%@\" instances", currentName]
                                                      target:nil action:nil];
    renameAllCheckbox.frame = NSMakeRect(12, 12, 200, 20);
    renameAllCheckbox.font = [NSFont systemFontOfSize:11];
    renameAllCheckbox.state = NSControlStateValueOn;
    [contentView addSubview:renameAllCheckbox];

    // Apply button
    NSButton *applyButton = [NSButton buttonWithTitle:@"Rename" target:nil action:nil];
    applyButton.frame = NSMakeRect(214, 8, 56, 28);
    applyButton.bezelStyle = NSBezelStyleRounded;
    applyButton.keyEquivalent = @"\r"; // Enter key
    [contentView addSubview:applyButton];

    // Create popover
    NSPopover *popover = [[NSPopover alloc] init];
    popover.behavior = NSPopoverBehaviorTransient;
    popover.contentSize = NSMakeSize(280, 80);

    NSViewController *vc = [[NSViewController alloc] init];
    vc.view = contentView;
    popover.contentViewController = vc;

    // Wire up the apply action
    __weak typeof(self) weakSelf = self;
    __weak NSPopover *weakPopover = popover;
    applyButton.target = self;
    applyButton.action = @selector(_speakerRenameApply:);

    // Store context for the action via objc_setAssociatedObject
    objc_setAssociatedObject(applyButton, "nameField", nameField, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(applyButton, "renameAll", renameAllCheckbox, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(applyButton, "oldName", currentName, OBJC_ASSOCIATION_COPY);
    objc_setAssociatedObject(applyButton, "segStart", @(segStart), OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(applyButton, "segEnd", @(segEnd), OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(applyButton, "popover", popover, OBJC_ASSOCIATION_RETAIN);

    // Show popover relative to the clicked text
    NSRange glyphRange = [self.textView.layoutManager glyphRangeForCharacterRange:NSMakeRange(charIdx, 1) actualCharacterRange:nil];
    NSRect rect = [self.textView.layoutManager boundingRectForGlyphRange:glyphRange inTextContainer:self.textView.textContainer];
    rect.origin.x += self.textView.textContainerOrigin.x;
    rect.origin.y += self.textView.textContainerOrigin.y;

    [popover showRelativeToRect:rect ofView:self.textView preferredEdge:NSMaxYEdge];

    // Focus the text field
    dispatch_async(dispatch_get_main_queue(), ^{
        [nameField selectText:nil];
        [nameField.window makeFirstResponder:nameField];
    });
}

- (void)_speakerRenameApply:(NSButton *)sender {
    NSTextField *nameField = objc_getAssociatedObject(sender, "nameField");
    NSButton *renameAllCheckbox = objc_getAssociatedObject(sender, "renameAll");
    NSString *oldName = objc_getAssociatedObject(sender, "oldName");
    NSNumber *segStartNum = objc_getAssociatedObject(sender, "segStart");
    NSNumber *segEndNum = objc_getAssociatedObject(sender, "segEnd");
    NSPopover *popover = objc_getAssociatedObject(sender, "popover");

    NSString *newName = nameField.stringValue;
    if (newName.length == 0 || [newName isEqualToString:oldName]) {
        [popover close];
        return;
    }

    BOOL renameAll = (renameAllCheckbox.state == NSControlStateValueOn);

    @synchronized (self.mutableWords) {
        if (renameAll) {
            // Rename all words with this speaker name
            for (SpliceKitTranscriptWord *word in self.mutableWords) {
                if ([word.speaker isEqualToString:oldName]) {
                    word.speaker = newName;
                }
            }
            SpliceKit_log(@"[Transcript] Renamed all \"%@\" -> \"%@\"", oldName, newName);
        } else {
            // Rename only this segment
            NSUInteger start = segStartNum.unsignedIntegerValue;
            NSUInteger end = segEndNum.unsignedIntegerValue;
            for (NSUInteger i = start; i <= end && i < self.mutableWords.count; i++) {
                self.mutableWords[i].speaker = newName;
            }
            SpliceKit_log(@"[Transcript] Renamed segment %lu-%lu \"%@\" -> \"%@\"",
                (unsigned long)start, (unsigned long)end, oldName, newName);
        }
    }

    [popover close];
    [self rebuildTextView];
}

@end

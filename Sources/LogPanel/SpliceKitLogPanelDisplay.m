//
//  SpliceKitLogPanelDisplay.m
//  Filters and batches log lines and updates the displayed history.
//

#import "SpliceKitLogPanelInternal.h"

static NSUInteger const kSKLogPanelMaxChars = 200000;

static NSUInteger const kSKLogPanelMaxPendingChars = 64000;
static NSUInteger const kSKLogPanelRepeatLimitCount = 2;

static NSUInteger SpliceKitLogPanel_lineCount(NSString *text) {
    if (text.length == 0) return 0;
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        if ([text characterAtIndex:i] == '\n') count += 1;
    }
    return MAX(count, 1);
}

static NSString *SpliceKitLogPanel_trimTrailingNewlines(NSString *line) {
    NSUInteger end = line.length;
    while (end > 0) {
        unichar c = [line characterAtIndex:end - 1];
        if (c != '\n' && c != '\r') break;
        end -= 1;
    }
    return [line substringToIndex:end];
}

static NSString *SpliceKitLogPanel_normalizedRepeatKey(NSString *line) {
    NSString *content = SpliceKitLogPanel_trimTrailingNewlines(line);
    if (content.length == 0) return @"";

    if ([content hasPrefix:@"["]) {
        NSRange firstClose = [content rangeOfString:@"]"];
        if (firstClose.location != NSNotFound) {
            NSUInteger cursor = SpliceKitLogPanel_skipSpaces(content, NSMaxRange(firstClose));
            return cursor < content.length ? [content substringFromIndex:cursor] : @"";
        }
    }

    NSUInteger timestampLength = SpliceKitLogPanel_unifiedTimestampLength(content);
    if (timestampLength > 0) {
        NSUInteger cursor = SpliceKitLogPanel_skipSpaces(content, timestampLength);
        NSString *withoutTimestamp = cursor < content.length ? [content substringFromIndex:cursor] : @"";

        NSRange pidOpen = [withoutTimestamp rangeOfString:@"["];
        if (pidOpen.location != NSNotFound) {
            NSRange pidClose = [withoutTimestamp rangeOfString:@"]"
                                                     options:0
                                                       range:NSMakeRange(pidOpen.location,
                                                                          withoutTimestamp.length - pidOpen.location)];
            if (pidClose.location != NSNotFound) {
                NSString *before = [withoutTimestamp substringToIndex:pidOpen.location];
                NSString *after = NSMaxRange(pidClose) < withoutTimestamp.length
                    ? [withoutTimestamp substringFromIndex:NSMaxRange(pidClose)]
                    : @"";
                return [before stringByAppendingString:after];
            }
        }
        return withoutTimestamp;
    }

    return content;
}

@implementation SpliceKitLogPanel (Display)

- (BOOL)lineMatchesFilter:(NSString *)line source:(SKLogLineSource)source {
    if (![self lineMatchesUnifiedMode:line]) {
        return NO;
    }

    SKLogPanelFilterScope scope = self.filterScope;
    SKLogLineKind kind = SpliceKitLogPanel_lineKind(line);

    switch (scope) {
        case SKLogPanelFilterScopeProblems:
            if (kind != SKLogLineKindUnifiedWarning &&
                kind != SKLogLineKindUnifiedError &&
                [line rangeOfString:@"error" options:NSCaseInsensitiveSearch].location == NSNotFound &&
                [line rangeOfString:@"fault" options:NSCaseInsensitiveSearch].location == NSNotFound &&
                [line rangeOfString:@"warn" options:NSCaseInsensitiveSearch].location == NSNotFound &&
                [line rangeOfString:@"failed" options:NSCaseInsensitiveSearch].location == NSNotFound &&
                [line rangeOfString:@"exception" options:NSCaseInsensitiveSearch].location == NSNotFound &&
                [line rangeOfString:@"crash" options:NSCaseInsensitiveSearch].location == NSNotFound &&
                [line rangeOfString:@"blocked" options:NSCaseInsensitiveSearch].location == NSNotFound) {
                return NO;
            }
            break;
        case SKLogPanelFilterScopeSpliceKit:
            if (source != SKLogLineSourceSpliceKit) return NO;
            break;
        case SKLogPanelFilterScopeUnified:
            if (source != SKLogLineSourceUnified) return NO;
            break;
        case SKLogPanelFilterScopeInteractions:
            if (source != SKLogLineSourceInteraction) return NO;
            break;
        case SKLogPanelFilterScopeAll:
            break;
    }

    NSString *filterText = self.filterText;
    if (filterText.length > 0 &&
        [line rangeOfString:filterText options:NSCaseInsensitiveSearch].location == NSNotFound) {
        return NO;
    }
    return YES;
}

- (NSString *)filteredTextFromString:(NSString *)text source:(SKLogLineSource)source {
    if (text.length == 0) return @"";

    NSMutableString *filtered = [NSMutableString string];
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByLines | NSStringEnumerationSubstringNotRequired
                          usingBlock:^(__unused NSString *substring, __unused NSRange substringRange,
                                       NSRange enclosingRange, __unused BOOL *stop) {
        NSString *line = [text substringWithRange:enclosingRange];
        if ([self lineMatchesFilter:line source:source]) {
            [filtered appendString:line];
        }
    }];
    return filtered;
}

- (void)resetRepeatLimitState {
    self.lastRepeatKey = nil;
    self.lastRepeatVisibleCount = 0;
}

- (NSString *)repeatLimitedTextFromString:(NSString *)text resetState:(BOOL)resetState {
    if (!text.length) {
        if (resetState) [self resetRepeatLimitState];
        return @"";
    }

    if (!self.repeatLimitEnabled) {
        if (resetState) [self resetRepeatLimitState];
        return text;
    }

    if (resetState) [self resetRepeatLimitState];

    NSMutableString *limited = [NSMutableString string];
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByLines | NSStringEnumerationSubstringNotRequired
                          usingBlock:^(__unused NSString *substring, __unused NSRange substringRange,
                                       NSRange enclosingRange, __unused BOOL *stop) {
        NSString *line = [text substringWithRange:enclosingRange];
        NSString *key = SpliceKitLogPanel_normalizedRepeatKey(line);
        if (key.length == 0) {
            [limited appendString:line];
            self.lastRepeatKey = nil;
            self.lastRepeatVisibleCount = 0;
            return;
        }

        if ([self.lastRepeatKey isEqualToString:key]) {
            self.lastRepeatVisibleCount += 1;
            if (self.lastRepeatVisibleCount <= kSKLogPanelRepeatLimitCount) {
                [limited appendString:line];
            }
            return;
        }

        self.lastRepeatKey = key;
        self.lastRepeatVisibleCount = 1;
        [limited appendString:line];
    }];
    return limited;
}

- (void)replaceDisplayedText:(NSString *)text {
    NSString *displayText = text.length ? text : @"";
    NSMutableAttributedString *output = [[NSMutableAttributedString alloc] init];
    [displayText enumerateSubstringsInRange:NSMakeRange(0, displayText.length)
                                    options:NSStringEnumerationByLines | NSStringEnumerationSubstringNotRequired
                                 usingBlock:^(__unused NSString *substring, __unused NSRange substringRange,
                                              NSRange enclosingRange, __unused BOOL *stop) {
        NSString *line = [displayText substringWithRange:enclosingRange];
        [output appendAttributedString:SpliceKitLogPanel_attributedStringForLine(line)];
    }];
    if (output.length == 0 && displayText.length > 0) {
        [output appendAttributedString:SpliceKitLogPanel_attributedStringForLine(displayText)];
    }
    [self.textView.textStorage setAttributedString:output];
}

- (void)appendDisplayedText:(NSString *)text {
    if (!text.length) return;
    NSMutableAttributedString *output = [[NSMutableAttributedString alloc] init];
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByLines | NSStringEnumerationSubstringNotRequired
                          usingBlock:^(__unused NSString *substring, __unused NSRange substringRange,
                                       NSRange enclosingRange, __unused BOOL *stop) {
        NSString *line = [text substringWithRange:enclosingRange];
        [output appendAttributedString:SpliceKitLogPanel_attributedStringForLine(line)];
    }];
    if (output.length == 0) {
        [output appendAttributedString:SpliceKitLogPanel_attributedStringForLine(text)];
    }
    [self.textView.textStorage appendAttributedString:output];
}

- (BOOL)isNearBottom {
    NSScrollView *scrollView = self.textView.enclosingScrollView;
    if (!scrollView) return YES;

    NSRect visibleRect = scrollView.contentView.documentVisibleRect;
    CGFloat distance = NSMaxY(self.textView.bounds) - NSMaxY(visibleRect);
    return distance <= 48.0;
}

- (void)clearPendingDisplayedText {
    @synchronized (self) {
        if (self.pendingDisplayText.length > 0) {
            [self.pendingDisplayText setString:@""];
        }
        self.pendingScrollToBottom = NO;
        self.pendingDroppedLineCount = 0;
    }

    [self.flushTimer invalidate];
    self.flushTimer = nil;
    [self resetRepeatLimitState];
}

- (void)enqueueDisplayedText:(NSString *)text wantsScroll:(BOOL)wantsScroll {
    if (!text.length) return;

    BOOL shouldSchedule = NO;
    @synchronized (self) {
        if (!self.pendingDisplayText) {
            self.pendingDisplayText = [NSMutableString string];
        }
        if ((self.pendingDisplayText.length + text.length) > kSKLogPanelMaxPendingChars) {
            self.pendingDroppedLineCount += SpliceKitLogPanel_lineCount(text);
        } else {
            [self.pendingDisplayText appendString:text];
        }
        self.pendingScrollToBottom = self.pendingScrollToBottom || wantsScroll;
        shouldSchedule = (self.flushTimer == nil);
    }

    if (!shouldSchedule) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized (self) {
            if (self.flushTimer) return;
            self.flushTimer = [NSTimer scheduledTimerWithTimeInterval:0.20
                                                               target:self
                                                             selector:@selector(flushPendingDisplayedText:)
                                                             userInfo:nil
                                                              repeats:NO];
        }
    });
}

- (void)flushPendingDisplayedText:(__unused NSTimer *)timer {
    self.flushTimer = nil;

    NSString *text = nil;
    BOOL wantsScroll = NO;
    NSUInteger droppedLineCount = 0;
    @synchronized (self) {
        if (self.pendingDisplayText.length == 0 && self.pendingDroppedLineCount == 0) return;
        text = self.pendingDisplayText.length > 0 ? [self.pendingDisplayText copy] : @"";
        [self.pendingDisplayText setString:@""];
        wantsScroll = self.pendingScrollToBottom;
        self.pendingScrollToBottom = NO;
        droppedLineCount = self.pendingDroppedLineCount;
        self.pendingDroppedLineCount = 0;
    }

    if (droppedLineCount > 0) {
        NSString *dropNotice = [NSString stringWithFormat:
            @"[%@] [Trace] Dropped %lu queued log lines while panel caught up\n",
            SpliceKitLogPanel_timestampString(), (unsigned long)droppedLineCount];
        text = [text stringByAppendingString:dropNotice];
    }

    text = [self repeatLimitedTextFromString:text resetState:NO];
    if (text.length == 0) return;

    BOOL shouldAutoScroll = wantsScroll &&
        ([self.textView.string hasPrefix:@"Waiting for"] || [self isNearBottom]);
    if ([self.textView.string hasPrefix:@"Waiting for"]) {
        [self replaceDisplayedText:@""];
    }
    [self appendDisplayedText:text];
    [self trimTextStorageIfNeeded];
    if (shouldAutoScroll) [self scrollToBottom];
}

- (void)trimTextStorageIfNeeded {
    NSTextStorage *storage = self.textView.textStorage;
    if (storage.length <= kSKLogPanelMaxChars) return;

    NSUInteger trim = storage.length - kSKLogPanelMaxChars;
    NSString *current = storage.string;
    NSRange firstNewline = [current rangeOfString:@"\n"
                                          options:0
                                            range:NSMakeRange(trim, current.length - trim)];
    NSUInteger cutoff = firstNewline.location == NSNotFound ? trim : NSMaxRange(firstNewline);
    [storage deleteCharactersInRange:NSMakeRange(0, cutoff)];
}

- (void)updateStatusLabel {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (self.includeSpliceKitLogs) [parts addObject:@"SpliceKit file"];
    if (self.includeUnifiedLogs) {
        [parts addObject:[NSString stringWithFormat:@"FCP unified (%@)", self.unifiedModeTitle]];
    }
    if (self.includeInteractionLogs) [parts addObject:@"Interaction trace"];

    NSMutableString *status = [NSMutableString string];
    if (parts.count > 0) {
        [status appendFormat:@"Showing %@", [parts componentsJoinedByString:@", "]];
    } else {
        [status appendString:@"No log sources enabled"];
    }

    NSMutableArray<NSString *> *filters = [NSMutableArray array];
    if (self.filterScope != SKLogPanelFilterScopeAll) {
        [filters addObject:self.filterScopeTitle];
    }
    if (self.filterText.length > 0) {
        [filters addObject:[NSString stringWithFormat:@"text=\"%@\"", self.filterText]];
    }
    if (filters.count > 0) {
        [status appendFormat:@" | Filter: %@", [filters componentsJoinedByString:@", "]];
    }
    if (self.repeatLimitEnabled) {
        [status appendFormat:@" | Repeat cap: %lu", (unsigned long)kSKLogPanelRepeatLimitCount];
    }

    self.statusLabel.stringValue = status;
    self.unifiedModePopup.enabled = self.includeUnifiedLogs;
}

- (void)rebuildDisplayedContent {
    [self clearPendingDisplayedText];

    NSMutableString *display = [NSMutableString string];
    BOOL hasAnyRawContent = NO;

    if (self.includeSpliceKitLogs) {
        NSString *splicekitText = [self recentSpliceKitLogText];
        if (splicekitText.length > 0) {
            hasAnyRawContent = YES;
            NSString *filtered = [self filteredTextFromString:splicekitText source:SKLogLineSourceSpliceKit];
            if (filtered.length > 0) [display appendString:filtered];
        }
    } else {
        NSString *path = SpliceKitLogPanel_logPath();
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
        self.readOffset = attrs ? [attrs fileSize] : 0;
    }

    NSString *unifiedText = [self unifiedHistoryText];
    if (self.includeUnifiedLogs && self.unifiedLines.count > 0) {
        hasAnyRawContent = YES;
        if (unifiedText.length > 0) {
            if (display.length > 0 && ![display hasSuffix:@"\n"]) [display appendString:@"\n"];
            if (display.length > 0) [display appendString:@"\n"];
            [display appendString:unifiedText];
        }
    }

    NSString *interactionText = [self interactionHistoryText];
    if (self.includeInteractionLogs && self.interactionLines.count > 0) {
        hasAnyRawContent = YES;
    }
    if (interactionText.length > 0) {
        if (display.length > 0 && ![display hasSuffix:@"\n"]) [display appendString:@"\n"];
        if (display.length > 0) [display appendString:@"\n"];
        [display appendString:interactionText];
    }

    if (display.length == 0) {
        if (hasAnyRawContent) {
            [display appendString:@"No log lines match current filters.\n"];
        } else if (self.includeUnifiedLogs || self.includeInteractionLogs) {
            [display appendString:@"Waiting for live log events...\n"];
        } else if (self.includeSpliceKitLogs) {
            [display appendString:@"Waiting for SpliceKit log output...\n"];
        } else {
            [display appendString:@"Enable at least one log source above.\n"];
        }
    }

    [self replaceDisplayedText:[self repeatLimitedTextFromString:display resetState:YES]];
    [self trimTextStorageIfNeeded];
    [self updateStatusLabel];
    [self scrollToBottom];
}

- (void)scrollToBottom {
    [self.textView scrollRangeToVisible:NSMakeRange(self.textView.string.length, 0)];
}

@end

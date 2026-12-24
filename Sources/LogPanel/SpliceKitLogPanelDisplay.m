//
//  SpliceKitLogPanelDisplay.m
//  Parses, filters, and formats log lines and updates the displayed history.
//

#import "SpliceKitLogPanelInternal.h"

static NSUInteger const kSKLogPanelMaxChars = 200000;

static NSUInteger const kSKLogPanelMaxPendingChars = 64000;
static NSUInteger const kSKLogPanelRepeatLimitCount = 2;

NSDictionary<NSAttributedStringKey, id> *SpliceKitLogPanel_textAttributes(void) {
    NSFont *font = nil;
    if (@available(macOS 15.0, *)) {
        font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    } else {
        font = [NSFont userFixedPitchFontOfSize:11];
    }
    return @{
        NSFontAttributeName: font ?: [NSFont systemFontOfSize:11],
        NSForegroundColorAttributeName: [NSColor textColor],
    };
}

typedef NS_ENUM(NSInteger, SKLogFragmentRole) {
    SKLogFragmentRoleBase = 0,
    SKLogFragmentRoleTimestamp,
    SKLogFragmentRoleTag,
    SKLogFragmentRoleLevel,
    SKLogFragmentRoleProcess,
    SKLogFragmentRolePID,
    SKLogFragmentRoleMetadata,
    SKLogFragmentRoleQuote,
    SKLogFragmentRolePrivate,
};

static NSUInteger SpliceKitLogPanel_lineCount(NSString *text) {
    if (text.length == 0) return 0;
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        if ([text characterAtIndex:i] == '\n') count += 1;
    }
    return MAX(count, 1);
}

SKLogLineKind SpliceKitLogPanel_lineKind(NSString *line) {
    if (line.length == 0 ||
        [line hasPrefix:@"Waiting for"] ||
        [line hasPrefix:@"Enable at least one log source"] ||
        [line hasPrefix:@"No log sources enabled"]) {
        return SKLogLineKindPlaceholder;
    }
    if ([line containsString:@"[Trace]"]) return SKLogLineKindTrace;
    if ([line containsString:@"[SpliceKit]"]) return SKLogLineKindSpliceKit;
    if ([line hasPrefix:@"20"]) {
        if ([line containsString:@" Fault "] || [line containsString:@" Error "]) {
            return SKLogLineKindUnifiedError;
        }
        if ([line containsString:@" Warning "] || [line containsString:@" Warn "]) {
            return SKLogLineKindUnifiedWarning;
        }
        if ([line containsString:@" Info "] ||
            [line containsString:@" Notice "] ||
            [line containsString:@" Default "]) {
            return SKLogLineKindUnifiedInfo;
        }
        if ([line containsString:@" Db "] || [line containsString:@" Debug "]) {
            return SKLogLineKindUnifiedDebug;
        }
        return SKLogLineKindUnifiedOther;
    }
    return SKLogLineKindUnifiedOther;
}

static NSDictionary<NSAttributedStringKey, id> *SpliceKitLogPanel_attributesForFragment(SKLogLineKind kind,
                                                                                        SKLogFragmentRole role) {
    static NSDictionary<NSAttributedStringKey, id> *attributeMap[SKLogLineKindUnifiedOther + 1][SKLogFragmentRolePrivate + 1];
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSFont *regularFont = nil;
        NSFont *mediumFont = nil;
        NSFont *semiboldFont = nil;
        if (@available(macOS 15.0, *)) {
            regularFont = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
            mediumFont = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightMedium];
            semiboldFont = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightSemibold];
        } else {
            regularFont = [NSFont userFixedPitchFontOfSize:11] ?: [NSFont systemFontOfSize:11];
            mediumFont = regularFont;
            semiboldFont = regularFont;
        }

        NSColor *baseColors[] = {
            [NSColor colorWithCalibratedWhite:0.62 alpha:1.0],
            [NSColor colorWithCalibratedRed:0.92 green:0.94 blue:1.0 alpha:1.0],
            [NSColor colorWithCalibratedRed:0.49 green:0.90 blue:0.78 alpha:1.0],
            [NSColor colorWithCalibratedRed:0.66 green:0.69 blue:0.76 alpha:1.0],
            [NSColor colorWithCalibratedRed:0.72 green:0.83 blue:1.0 alpha:1.0],
            [NSColor colorWithCalibratedRed:1.0 green:0.78 blue:0.43 alpha:1.0],
            [NSColor colorWithCalibratedRed:1.0 green:0.46 blue:0.46 alpha:1.0],
            [NSColor colorWithCalibratedRed:0.86 green:0.87 blue:0.90 alpha:1.0],
        };

        for (NSInteger rawKind = SKLogLineKindPlaceholder; rawKind <= SKLogLineKindUnifiedOther; rawKind++) {
            NSColor *levelColor = baseColors[rawKind];
            NSColor *tagColor = rawKind == SKLogLineKindTrace
                ? [NSColor colorWithCalibratedRed:0.49 green:0.90 blue:0.78 alpha:1.0]
                : (rawKind == SKLogLineKindSpliceKit
                    ? [NSColor colorWithCalibratedRed:0.72 green:0.83 blue:1.0 alpha:1.0]
                    : levelColor);
            NSColor *timestampColor = [NSColor colorWithCalibratedRed:0.56 green:0.82 blue:1.00 alpha:1.0];
            NSColor *processColor = [NSColor colorWithCalibratedRed:0.95 green:0.95 blue:0.99 alpha:1.0];
            NSColor *pidColor = [NSColor colorWithCalibratedRed:0.78 green:0.72 blue:1.00 alpha:1.0];
            NSColor *metadataColor = [NSColor colorWithCalibratedRed:1.00 green:0.82 blue:0.56 alpha:1.0];
            NSColor *quoteColor = [NSColor colorWithCalibratedRed:0.69 green:0.93 blue:0.73 alpha:1.0];
            NSColor *privateColor = [NSColor colorWithCalibratedWhite:0.72 alpha:1.0];

            attributeMap[rawKind][SKLogFragmentRoleBase] = @{
                NSFontAttributeName: regularFont,
                NSForegroundColorAttributeName: baseColors[rawKind],
            };
            attributeMap[rawKind][SKLogFragmentRoleTimestamp] = @{
                NSFontAttributeName: semiboldFont,
                NSForegroundColorAttributeName: timestampColor,
            };
            attributeMap[rawKind][SKLogFragmentRoleTag] = @{
                NSFontAttributeName: semiboldFont,
                NSForegroundColorAttributeName: tagColor,
            };
            attributeMap[rawKind][SKLogFragmentRoleLevel] = @{
                NSFontAttributeName: semiboldFont,
                NSForegroundColorAttributeName: levelColor,
            };
            attributeMap[rawKind][SKLogFragmentRoleProcess] = @{
                NSFontAttributeName: mediumFont,
                NSForegroundColorAttributeName: processColor,
            };
            attributeMap[rawKind][SKLogFragmentRolePID] = @{
                NSFontAttributeName: mediumFont,
                NSForegroundColorAttributeName: pidColor,
            };
            attributeMap[rawKind][SKLogFragmentRoleMetadata] = @{
                NSFontAttributeName: mediumFont,
                NSForegroundColorAttributeName: metadataColor,
            };
            attributeMap[rawKind][SKLogFragmentRoleQuote] = @{
                NSFontAttributeName: mediumFont,
                NSForegroundColorAttributeName: quoteColor,
            };
            attributeMap[rawKind][SKLogFragmentRolePrivate] = @{
                NSFontAttributeName: regularFont,
                NSForegroundColorAttributeName: privateColor,
            };
        }
    });

    return attributeMap[kind][role];
}

static NSDictionary<NSAttributedStringKey, id> *SpliceKitLogPanel_attributesForLine(NSString *line) {
    return SpliceKitLogPanel_attributesForFragment(SpliceKitLogPanel_lineKind(line),
                                                   SKLogFragmentRoleBase);
}

static void SpliceKitLogPanel_appendString(NSMutableAttributedString *output,
                                           NSString *text,
                                           NSDictionary<NSAttributedStringKey, id> *attributes) {
    if (text.length == 0) return;
    [output appendAttributedString:[[NSAttributedString alloc] initWithString:text attributes:attributes]];
}

static void SpliceKitLogPanel_appendRange(NSMutableAttributedString *output,
                                          NSString *source,
                                          NSRange range,
                                          NSDictionary<NSAttributedStringKey, id> *attributes) {
    if (range.location == NSNotFound || range.length == 0) return;
    SpliceKitLogPanel_appendString(output, [source substringWithRange:range], attributes);
}

static NSUInteger SpliceKitLogPanel_skipSpaces(NSString *text, NSUInteger index) {
    while (index < text.length && [text characterAtIndex:index] == ' ') index += 1;
    return index;
}

static NSUInteger SpliceKitLogPanel_unifiedTimestampLength(NSString *line) {
    if (line.length < 23) return 0;
    if ([line characterAtIndex:4] != '-' ||
        [line characterAtIndex:7] != '-' ||
        [line characterAtIndex:10] != ' ' ||
        [line characterAtIndex:13] != ':' ||
        [line characterAtIndex:16] != ':' ||
        [line characterAtIndex:19] != '.') {
        return 0;
    }
    return 23;
}

static void SpliceKitLogPanel_appendHighlightedBody(NSMutableAttributedString *output,
                                                    NSString *body,
                                                    SKLogLineKind kind) {
    NSDictionary<NSAttributedStringKey, id> *baseAttrs =
        SpliceKitLogPanel_attributesForFragment(kind, SKLogFragmentRoleBase);
    NSDictionary<NSAttributedStringKey, id> *quoteAttrs =
        SpliceKitLogPanel_attributesForFragment(kind, SKLogFragmentRoleQuote);
    NSDictionary<NSAttributedStringKey, id> *privateAttrs =
        SpliceKitLogPanel_attributesForFragment(kind, SKLogFragmentRolePrivate);

    NSUInteger cursor = 0;
    while (cursor < body.length) {
        NSRange privateRange = [body rangeOfString:@"<private>"
                                           options:0
                                             range:NSMakeRange(cursor, body.length - cursor)];
        NSRange quoteStart = [body rangeOfString:@"\""
                                         options:0
                                           range:NSMakeRange(cursor, body.length - cursor)];

        NSUInteger nextLocation = NSNotFound;
        BOOL isPrivate = NO;
        if (privateRange.location != NSNotFound) {
            nextLocation = privateRange.location;
            isPrivate = YES;
        }
        if (quoteStart.location != NSNotFound &&
            (nextLocation == NSNotFound || quoteStart.location < nextLocation)) {
            nextLocation = quoteStart.location;
            isPrivate = NO;
        }

        if (nextLocation == NSNotFound) {
            SpliceKitLogPanel_appendRange(output, body, NSMakeRange(cursor, body.length - cursor), baseAttrs);
            break;
        }

        if (nextLocation > cursor) {
            SpliceKitLogPanel_appendRange(output, body, NSMakeRange(cursor, nextLocation - cursor), baseAttrs);
        }

        if (isPrivate) {
            SpliceKitLogPanel_appendRange(output, body, privateRange, privateAttrs);
            cursor = NSMaxRange(privateRange);
            continue;
        }

        NSRange quoteEnd = [body rangeOfString:@"\""
                                       options:0
                                         range:NSMakeRange(quoteStart.location + 1,
                                                            body.length - quoteStart.location - 1)];
        NSUInteger end = quoteEnd.location == NSNotFound ? body.length : NSMaxRange(quoteEnd);
        SpliceKitLogPanel_appendRange(output, body, NSMakeRange(quoteStart.location, end - quoteStart.location), quoteAttrs);
        cursor = end;
    }
}

static NSMutableAttributedString *SpliceKitLogPanel_attributedStringForLine(NSString *line) {
    SKLogLineKind kind = SpliceKitLogPanel_lineKind(line);
    NSDictionary<NSAttributedStringKey, id> *baseAttrs =
        SpliceKitLogPanel_attributesForFragment(kind, SKLogFragmentRoleBase);
    NSMutableAttributedString *output = [[NSMutableAttributedString alloc] init];

    NSUInteger contentLength = line.length;
    while (contentLength > 0) {
        unichar tail = [line characterAtIndex:contentLength - 1];
        if (tail != '\n' && tail != '\r') break;
        contentLength -= 1;
    }

    NSString *content = [line substringToIndex:contentLength];
    NSString *suffix = [line substringFromIndex:contentLength];
    if (content.length == 0) {
        SpliceKitLogPanel_appendString(output, line, baseAttrs);
        return output;
    }

    if ([content hasPrefix:@"["]) {
        NSRange closing = [content rangeOfString:@"]"];
        if (closing.location != NSNotFound) {
            SpliceKitLogPanel_appendRange(output, content, NSMakeRange(0, NSMaxRange(closing)),
                                          SpliceKitLogPanel_attributesForFragment(kind, SKLogFragmentRoleTimestamp));
            NSUInteger cursor = NSMaxRange(closing);
            NSUInteger spaced = SpliceKitLogPanel_skipSpaces(content, cursor);
            if (spaced > cursor) {
                SpliceKitLogPanel_appendRange(output, content, NSMakeRange(cursor, spaced - cursor), baseAttrs);
                cursor = spaced;
            }
            if (cursor < content.length && [content characterAtIndex:cursor] == '[') {
                NSRange tagClose = [content rangeOfString:@"]"
                                                  options:0
                                                    range:NSMakeRange(cursor, content.length - cursor)];
                if (tagClose.location != NSNotFound) {
                    SpliceKitLogPanel_appendRange(output, content,
                                                  NSMakeRange(cursor, NSMaxRange(tagClose) - cursor),
                                                  SpliceKitLogPanel_attributesForFragment(kind, SKLogFragmentRoleTag));
                    cursor = NSMaxRange(tagClose);
                    if (cursor < content.length) {
                        SpliceKitLogPanel_appendHighlightedBody(output, [content substringFromIndex:cursor], kind);
                    }
                    if (suffix.length > 0) SpliceKitLogPanel_appendString(output, suffix, baseAttrs);
                    return output;
                }
            }
        }
    }

    NSUInteger timestampLength = SpliceKitLogPanel_unifiedTimestampLength(content);
    if (timestampLength > 0) {
        NSUInteger cursor = 0;
        SpliceKitLogPanel_appendRange(output, content, NSMakeRange(0, timestampLength),
                                      SpliceKitLogPanel_attributesForFragment(kind, SKLogFragmentRoleTimestamp));
        cursor = timestampLength;

        NSUInteger spaced = SpliceKitLogPanel_skipSpaces(content, cursor);
        if (spaced > cursor) {
            SpliceKitLogPanel_appendRange(output, content, NSMakeRange(cursor, spaced - cursor), baseAttrs);
            cursor = spaced;
        }

        NSUInteger levelEnd = cursor;
        while (levelEnd < content.length && [content characterAtIndex:levelEnd] != ' ') levelEnd += 1;
        if (levelEnd > cursor) {
            SpliceKitLogPanel_appendRange(output, content, NSMakeRange(cursor, levelEnd - cursor),
                                          SpliceKitLogPanel_attributesForFragment(kind, SKLogFragmentRoleLevel));
            cursor = levelEnd;
        }

        spaced = SpliceKitLogPanel_skipSpaces(content, cursor);
        if (spaced > cursor) {
            SpliceKitLogPanel_appendRange(output, content, NSMakeRange(cursor, spaced - cursor), baseAttrs);
            cursor = spaced;
        }

        NSRange pidOpen = [content rangeOfString:@"[" options:0 range:NSMakeRange(cursor, content.length - cursor)];
        if (pidOpen.location != NSNotFound && pidOpen.location > cursor) {
            SpliceKitLogPanel_appendRange(output, content, NSMakeRange(cursor, pidOpen.location - cursor),
                                          SpliceKitLogPanel_attributesForFragment(kind, SKLogFragmentRoleProcess));
            NSRange pidClose = [content rangeOfString:@"]"
                                              options:0
                                                range:NSMakeRange(pidOpen.location, content.length - pidOpen.location)];
            if (pidClose.location != NSNotFound) {
                SpliceKitLogPanel_appendRange(output, content,
                                              NSMakeRange(pidOpen.location, NSMaxRange(pidClose) - pidOpen.location),
                                              SpliceKitLogPanel_attributesForFragment(kind, SKLogFragmentRolePID));
                cursor = NSMaxRange(pidClose);
            } else {
                cursor = pidOpen.location;
            }
        }

        while (cursor < content.length) {
            spaced = SpliceKitLogPanel_skipSpaces(content, cursor);
            if (spaced > cursor) {
                SpliceKitLogPanel_appendRange(output, content, NSMakeRange(cursor, spaced - cursor), baseAttrs);
                cursor = spaced;
            }
            if (cursor >= content.length) break;

            unichar opener = [content characterAtIndex:cursor];
            unichar closer = 0;
            if (opener == '[') closer = ']';
            else if (opener == '(') closer = ')';
            else break;

            NSRange closeRange = [content rangeOfString:[NSString stringWithCharacters:&closer length:1]
                                                options:0
                                                  range:NSMakeRange(cursor, content.length - cursor)];
            if (closeRange.location == NSNotFound) break;

            SpliceKitLogPanel_appendRange(output, content,
                                          NSMakeRange(cursor, NSMaxRange(closeRange) - cursor),
                                          SpliceKitLogPanel_attributesForFragment(kind, SKLogFragmentRoleMetadata));
            cursor = NSMaxRange(closeRange);
        }

        if (cursor < content.length) {
            SpliceKitLogPanel_appendHighlightedBody(output, [content substringFromIndex:cursor], kind);
        }
        if (suffix.length > 0) SpliceKitLogPanel_appendString(output, suffix, baseAttrs);
        return output;
    }

    SpliceKitLogPanel_appendHighlightedBody(output, content, kind);
    if (suffix.length > 0) SpliceKitLogPanel_appendString(output, suffix, baseAttrs);
    return output;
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

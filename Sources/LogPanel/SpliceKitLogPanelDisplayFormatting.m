//
//  SpliceKitLogPanelDisplayFormatting.m
//  Classifies and highlights log lines and formats their fragments for display.
//

#import "SpliceKitLogPanelInternal.h"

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

NSUInteger SpliceKitLogPanel_skipSpaces(NSString *text, NSUInteger index) {
    while (index < text.length && [text characterAtIndex:index] == ' ') index += 1;
    return index;
}

NSUInteger SpliceKitLogPanel_unifiedTimestampLength(NSString *line) {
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

NSMutableAttributedString *SpliceKitLogPanel_attributedStringForLine(NSString *line) {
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

//
//  SpliceKitCaptionPanelTimeline.m
//  Creates styled title storylines and native captions directly on the Final Cut Pro timeline.
//

#import "SpliceKitCaptionPanelInternal.h"

static NSString * const kSpliceKitRuntimeCaptionTemplateMatch =
    @"Bumper:Opener.localized/Basic Title.localized/Basic Title.moti";
NSString * const kSpliceKitCaptionStorylineName = @"SpliceKit Storyline";

// The runtime/native insertion path uses FCP's built-in Basic Title template so
// connected titles render on any installation without any external template.
NSString *SpliceKitLegacyCaptionStorylineName(void) {
    static NSString *name = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        name = [@[ @"m", @"Captions Storyline" ] componentsJoinedByString:@""];
    });
    return name;
}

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

static id SpliceKitCaption_newGapComponent(CMTime duration, CMTime sampleDuration) {
    Class gapClass = objc_getClass("FFAnchoredGapGeneratorComponent");
    SEL gapSel = NSSelectorFromString(@"newGap:ofSampleDuration:");
    if (![gapClass respondsToSelector:gapSel]) return nil;
    typedef id (*NewGap)(id, SEL, CMTime, CMTime) __attribute__((ns_returns_retained));
    return ((NewGap)objc_msgSend)(gapClass, gapSel, duration, sampleDuration);
}

BOOL SpliceKitCaption_usesWordHighlightRuntimeStyle(SpliceKitCaptionStyle *style) {
    return (style &&
            style.wordByWordHighlight &&
            [style.highlightColor isKindOfClass:[NSColor class]]);
}

static NSAttributedString *SpliceKitCaption_makeGeneratorAttributedString(NSString *text,
                                                                         SpliceKitCaptionStyle *style) {
    NSString *safeText = text ?: @"";
    NSColor *textColor = style.textColor ?: [NSColor whiteColor];
    NSString *fontName = style.font ?: @"Helvetica-Bold";
    CGFloat fontSize = style.fontSize > 0 ? style.fontSize : 72.0;
    NSFont *font = [NSFont fontWithName:fontName size:fontSize];
    if (!font) font = [NSFont boldSystemFontOfSize:fontSize];

    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.alignment = NSTextAlignmentCenter;
    paragraph.lineBreakMode = NSLineBreakByWordWrapping;

    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: textColor,
        NSParagraphStyleAttributeName: paragraph,
    };
    return [[NSAttributedString alloc] initWithString:safeText attributes:attrs];
}

static NSMutableDictionary<NSAttributedStringKey, id> *SpliceKitCaption_generatorTextAttributes(SpliceKitCaptionStyle *style,
                                                                                                 NSColor *fillColor) {
    NSString *fontName = style.font ?: @"Helvetica-Bold";
    CGFloat fontSize = style.fontSize > 0 ? style.fontSize : 72.0;
    NSFont *font = [NSFont fontWithName:fontName size:fontSize];
    if (!font) font = [NSFont boldSystemFontOfSize:fontSize];

    NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
    paragraph.alignment = NSTextAlignmentCenter;
    paragraph.lineBreakMode = NSLineBreakByWordWrapping;

    NSMutableDictionary<NSAttributedStringKey, id> *attrs = [@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: fillColor ?: [NSColor whiteColor],
        NSParagraphStyleAttributeName: paragraph,
        NSLigatureAttributeName: @0,
    } mutableCopy];

    if (SpliceKitCaption_usesWordHighlightRuntimeStyle(style)) {
        // Match the older word-progress generator more closely so runtime titles
        // keep the tighter, heavier-looking tracking the user expects.
        attrs[NSKernAttributeName] = @(-3.2);
    }

    if (style.outlineColor && style.outlineWidth > 0) {
        attrs[NSStrokeColorAttributeName] = style.outlineColor;
        // Negative width renders fill + stroke, which is what the preview and FCPXML path use.
        attrs[NSStrokeWidthAttributeName] = @(-style.outlineWidth);
    }

    if (style.shadowColor && style.shadowBlurRadius > 0) {
        NSShadow *shadow = [[NSShadow alloc] init];
        shadow.shadowColor = style.shadowColor;
        if (SpliceKitCaption_usesWordHighlightRuntimeStyle(style)) {
            shadow.shadowBlurRadius = 2.43;
            shadow.shadowOffset = NSMakeSize(3.54, -3.54);
        } else {
            shadow.shadowBlurRadius = style.shadowBlurRadius;
            shadow.shadowOffset = NSMakeSize(style.shadowOffsetX, -style.shadowOffsetY);
        }
        attrs[NSShadowAttributeName] = shadow;
    }

    return attrs;
}

NSAttributedString *SpliceKitCaption_makeHighlightedGeneratorAttributedStringFromWords(NSArray<NSString *> *displayWords,
                                                                                              NSUInteger activeWordIndex,
                                                                                              SpliceKitCaptionStyle *style) {
    if (![displayWords isKindOfClass:[NSArray class]] || displayWords.count == 0) {
        return SpliceKitCaption_makeGeneratorAttributedString(@"", style);
    }

    NSColor *baseColor = style.textColor ?: [NSColor whiteColor];
    NSColor *highlightColor = style.highlightColor ?: [NSColor yellowColor];

    NSDictionary *baseAttrs = SpliceKitCaption_generatorTextAttributes(style, baseColor);
    NSDictionary *highlightAttrs = SpliceKitCaption_generatorTextAttributes(style, highlightColor);

    NSMutableAttributedString *result = [[NSMutableAttributedString alloc] init];
    for (NSUInteger i = 0; i < displayWords.count; i++) {
        NSString *wordText = [displayWords[i] isKindOfClass:[NSString class]] ? displayWords[i] : @"";
        if (i > 0) {
            [result appendAttributedString:[[NSAttributedString alloc] initWithString:@" " attributes:baseAttrs]];
        }
        NSDictionary *attrs = (i == activeWordIndex) ? highlightAttrs : baseAttrs;
        [result appendAttributedString:[[NSAttributedString alloc] initWithString:wordText attributes:attrs]];
    }
    return result;
}

NSAttributedString *SpliceKitCaption_effectFieldAttributedText(id effect) {
    if (!effect) return nil;

    SEL getTextSel = NSSelectorFromString(@"textForField:");
    if (![effect respondsToSelector:getTextSel]) return nil;

    @try {
        id readBack = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(effect, getTextSel, 0);
        if ([readBack isKindOfClass:[NSAttributedString class]] &&
            [(NSAttributedString *)readBack length] > 0) {
            return readBack;
        }
    } @catch (__unused NSException *e) {}

    return nil;
}

NSAttributedString *SpliceKitCaption_mergeAttributedTextWithTemplate(NSAttributedString *desired,
                                                                            NSDictionary<NSAttributedStringKey, id> *templateAttrs) {
    if (desired.length == 0 || templateAttrs.count == 0) return desired;

    NSMutableAttributedString *merged = [[NSMutableAttributedString alloc] initWithString:desired.string];
    [desired enumerateAttributesInRange:NSMakeRange(0, desired.length)
                                options:0
                             usingBlock:^(NSDictionary<NSAttributedStringKey, id> *attrs,
                                          NSRange range,
                                          __unused BOOL *stop) {
        NSMutableDictionary<NSAttributedStringKey, id> *runAttrs = [templateAttrs mutableCopy];
        if (attrs.count > 0) {
            [runAttrs addEntriesFromDictionary:attrs];
        }
        [merged setAttributes:runAttrs range:range];
    }];
    return merged;
}

NSAttributedString *SpliceKitCaption_normalizeEffectText(id effect, NSAttributedString *text) {
    typedef id (*NormalizeText)(id, SEL, id, NSUInteger) __attribute__((ns_returns_retained));
    id normalized = ((NormalizeText)objc_msgSend)(
        effect, NSSelectorFromString(@"_newAttributedString:forField:"), [text mutableCopy], 0);
    return [normalized isKindOfClass:[NSAttributedString class]] && [normalized length] > 0 ? normalized : text;
}

id SpliceKitCaption_primaryObjectForSequence(id sequence) {
    if (!sequence) return nil;
    SEL primarySel = NSSelectorFromString(@"primaryObject");
    if (![sequence respondsToSelector:primarySel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(sequence, primarySel);
}

static NSUInteger SpliceKitCaption_removeExistingCaptionStorylines(id sequence, NSString *storylineName) {
    id primary = SpliceKitCaption_primaryObjectForSequence(sequence);
    if (!primary) return 0;

    SEL itemsSel = NSSelectorFromString(@"containedItems");
    NSArray *items = [primary respondsToSelector:itemsSel]
        ? ((id (*)(id, SEL))objc_msgSend)(primary, itemsSel)
        : nil;
    if (![items isKindOfClass:[NSArray class]] || items.count == 0) return 0;

    NSUInteger removed = 0;
    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    SEL displayNameSel = NSSelectorFromString(@"displayName");
    SEL removeAnchoredItemsSel = NSSelectorFromString(@"removeAnchoredItemsObject:");
    SEL removeAnchoredSel = NSSelectorFromString(@"removeAnchoredObject:");

    for (id item in items) {
        if (![item respondsToSelector:anchoredSel]) continue;
        id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
        NSArray *anchored = nil;
        if ([anchoredRaw isKindOfClass:[NSSet class]]) {
            anchored = [(NSSet *)anchoredRaw allObjects];
        } else if ([anchoredRaw isKindOfClass:[NSArray class]]) {
            anchored = [anchoredRaw copy];
        }
        if (anchored.count == 0) continue;

        for (id anchoredObject in anchored) {
            NSString *className = NSStringFromClass([anchoredObject class]) ?: @"";
            if (![className containsString:@"Collection"]) continue;

            NSString *displayName = nil;
            @try {
                if ([anchoredObject respondsToSelector:displayNameSel]) {
                    id name = ((id (*)(id, SEL))objc_msgSend)(anchoredObject, displayNameSel);
                    if ([name isKindOfClass:[NSString class]]) displayName = name;
                }
            } @catch (NSException *e) {}

            if (storylineName.length > 0 && ![displayName isEqualToString:storylineName]) continue;

            if ([item respondsToSelector:removeAnchoredItemsSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(item, removeAnchoredItemsSel, anchoredObject);
                removed++;
            } else if ([item respondsToSelector:removeAnchoredSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(item, removeAnchoredSel, anchoredObject);
                removed++;
            }
        }
    }

    return removed;
}

BOOL SpliceKitCaption_isGeneratorTitleObject(id obj) {
    if (!obj) return NO;
    NSString *className = NSStringFromClass([obj class]) ?: @"";
    if ([className containsString:@"Gap"]) return NO;
    if ([className containsString:@"Generator"]) return YES;
    SEL effectSel = NSSelectorFromString(@"effect");
    if ([obj respondsToSelector:effectSel]) {
        id effect = ((id (*)(id, SEL))objc_msgSend)(obj, effectSel);
        return (effect != nil);
    }
    return NO;
}

BOOL SpliceKitCaption_applyGeneratorPositionYOffset(id titleObject, CGFloat yOffset, BOOL saveToEffect) {
    @try {
        SEL effectSel = NSSelectorFromString(@"effect");
        id effect = [titleObject respondsToSelector:effectSel]
            ? ((id (*)(id, SEL))objc_msgSend)(titleObject, effectSel)
            : nil;
        id channelFolder = ((id (*)(id, SEL))objc_msgSend)(effect, NSSelectorFromString(@"channelFolder"));
        if (!channelFolder) return NO;

        Class pos3DClass = objc_getClass("CHChannelPosition3D");
        NSMutableArray *stack = [NSMutableArray arrayWithObject:channelFolder];
        while (stack.count > 0) {
            id node = stack.lastObject;
            [stack removeLastObject];
            if (pos3DClass && [node isKindOfClass:pos3DClass]) {
                NSString *name = ((id (*)(id, SEL))objc_msgSend)(node, NSSelectorFromString(@"name"));
                if ([name isEqualToString:@"Position"]) {
                    id parent = [node respondsToSelector:NSSelectorFromString(@"parent")]
                        ? ((id (*)(id, SEL))objc_msgSend)(node, NSSelectorFromString(@"parent")) : nil;
                    NSString *parentName = parent
                        ? ((id (*)(id, SEL))objc_msgSend)(parent, NSSelectorFromString(@"name")) : nil;
                    if ([parentName isEqualToString:@"Transform"]) {
                        SEL ySel = NSSelectorFromString(@"yChannel");
                        SEL setSel = NSSelectorFromString(@"setCurveDoubleValue:atTime:options:");
                        id yChannel = [node respondsToSelector:ySel] ? ((id (*)(id, SEL))objc_msgSend)(node, ySel) : nil;
                        if (![yChannel respondsToSelector:setSel]) return NO;
                        ((void (*)(id, SEL, double, CMTime, unsigned int))objc_msgSend)(
                            yChannel, setSel, yOffset, kCMTimeIndefinite, 0);
                        return !saveToEffect || SpliceKit_saveMotionChannel(effect, node);
                    }
                }
            }

            SEL childSel = NSSelectorFromString(@"children");
            if ([node respondsToSelector:childSel]) {
                NSArray *children = ((id (*)(id, SEL))objc_msgSend)(node, childSel);
                if ([children isKindOfClass:[NSArray class]]) {
                    [stack addObjectsFromArray:children];
                }
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Captions] Failed to set generator position: %@", e.reason);
    }

    return NO;
}

static NSDictionary *SpliceKitCaption_storylineVerification(id storyline) {
    NSArray *items = ((id (*)(id, SEL))objc_msgSend)(storyline, NSSelectorFromString(@"containedItems"));
    id firstTitle = nil;
    NSUInteger titleCount = 0;
    for (id item in items) {
        if (!SpliceKitCaption_isGeneratorTitleObject(item)) continue;
        if (!firstTitle) firstTitle = item;
        titleCount++;
    }

    SEL effectSel = NSSelectorFromString(@"effect");
    id effect = [firstTitle respondsToSelector:effectSel] ? ((id (*)(id, SEL))objc_msgSend)(firstTitle, effectSel) : nil;
    NSAttributedString *actualText = SpliceKitCaption_effectFieldAttributedText(effect);
    NSFont *font = [actualText attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
    return @{
        @"text": [actualText.string copy] ?: @"",
        @"fontSize": @(font.pointSize),
        @"fontFamily": font.familyName ?: @"unknown",
        @"connectedTitleCount": @(titleCount),
    };
}

- (NSDictionary *)addCaptionTitlesDirectlyToTimeline {
    SpliceKitCaptionStyle *s = self.style;
    NSArray<NSDictionary *> *runtimeEntries = [self runtimeEntriesForStyle:s];
    int fdN = MAX(self.fdNum, 1), fdD = MAX(self.fdDen, 1);
    CMTime frame = CMTimeMake(fdN, fdD);
    double frameDuration = (double)fdN / fdD;
    BOOL needsPosition = (s.position != SpliceKitCaptionPositionCenter || s.customYOffset != 0);
    CGFloat yOffset = needsPosition ? [self yOffsetForStyle:s] : 0;

    __block NSUInteger removedExistingCaptionCollections = 0;
    __block NSUInteger titleCount = 0;
    __block NSDictionary *verification = nil;
    __block NSString *error = @"Final Cut Pro is busy and did not start the edit";

    SpliceKit_executeOnMainThread(^{
        __block id connectedStoryline = nil;
        error = SpliceKit_performTimelineEdit(@"Add Captions", ^NSString *(__unused id timeline, id sequence, id root) {
            removedExistingCaptionCollections = SpliceKitCaption_removeExistingCaptionStorylines(
                sequence, SpliceKitLegacyCaptionStorylineName());
            removedExistingCaptionCollections += SpliceKitCaption_removeExistingCaptionStorylines(
                sequence, kSpliceKitCaptionStorylineName);
            if (runtimeEntries.count == 0) return @"No non-empty caption segments to insert";

            id prototype = SpliceKit_newTitlePrototype(kSpliceKitRuntimeCaptionTemplateMatch, frame);
            if (!prototype) return @"Failed to create the caption title prototype";

            id effect = ((id (*)(id, SEL))objc_msgSend)(prototype, NSSelectorFromString(@"effect"));
            SEL setTextSel = NSSelectorFromString(@"setText:forField:");
            SEL saveTextSel = NSSelectorFromString(@"saveDirtyTextToEffectValues");
            if (![effect respondsToSelector:setTextSel] || ![effect respondsToSelector:saveTextSel] ||
                ![effect respondsToSelector:NSSelectorFromString(@"_newAttributedString:forField:")]) {
                return @"The caption title effect does not support saving styled text";
            }
            if (needsPosition && !SpliceKitCaption_applyGeneratorPositionYOffset(prototype, yOffset, YES)) {
                return @"Failed to save the caption title position";
            }

            // Keep the original template attributes, not the previous caption's first run.
            NSAttributedString *template = SpliceKitCaption_effectFieldAttributedText(effect);
            NSDictionary *templateAttrs = [[template attributesAtIndex:0 effectiveRange:NULL] copy];

            Class collectionClass = objc_getClass("FFAnchoredCollection");
            SEL initSel = NSSelectorFromString(@"initWithDisplayName:");
            if (![collectionClass instancesRespondToSelector:initSel]) return @"Could not find the anchored collection class";
            typedef id (*InitCollection)(__attribute__((ns_consumed)) id, SEL, id) __attribute__((ns_returns_retained));
            id storyline = ((InitCollection)objc_msgSend)([collectionClass alloc], initSel, kSpliceKitCaptionStorylineName);
            if (!storyline) return @"Failed to create anchored collection";

            ((void (*)(id, SEL, BOOL))objc_msgSend)(storyline, NSSelectorFromString(@"setIsSpine:"), YES);
            SEL setContentCreatedSel = NSSelectorFromString(@"setContentCreated:");
            if ([storyline respondsToSelector:setContentCreatedSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(storyline, setContentCreatedSel, [NSDate date]);
            }
            SEL setAngleIDSel = NSSelectorFromString(@"setAngleID:");
            if ([storyline respondsToSelector:setAngleIDSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(storyline, setAngleIDSel, @"");
            }
            SEL setUnclippedStartSel = NSSelectorFromString(@"setUnclippedStart:");
            if ([storyline respondsToSelector:setUnclippedStartSel]) {
                ((void (*)(id, SEL, CMTime))objc_msgSend)(storyline, setUnclippedStartSel, CMTimeMake(0, fdD));
            }
            SEL addContainedSel = NSSelectorFromString(@"addObjectToContainedItems:");
            if (![storyline respondsToSelector:addContainedSel]) return @"Anchored collection cannot accept contained items";

            long long cursorFrames = 0;
            for (NSDictionary *entry in runtimeEntries) {
                NSString *text = entry[@"text"];
                double entryStart = [entry[@"startTime"] doubleValue];
                double entryDuration = [entry[@"duration"] doubleValue];
                double resolvedEnd = [entry[@"endTime"] doubleValue];
                if (!isfinite(resolvedEnd) || resolvedEnd <= entryStart) {
                    double fallbackDuration = (isfinite(entryDuration) && entryDuration > 0) ? entryDuration : frameDuration;
                    resolvedEnd = entryStart + fallbackDuration;
                }

                long long startFrames = SpliceKitCaption_frameCountForSeconds(entryStart, fdN, fdD, YES);
                long long endFrames = SpliceKitCaption_frameCountForSeconds(resolvedEnd, fdN, fdD, NO);
                if (endFrames <= startFrames) endFrames = startFrames + 1;
                if (startFrames < cursorFrames) {
                    startFrames = cursorFrames;
                    if (endFrames <= startFrames) endFrames = startFrames + 1;
                }
                long long durationFrames = MAX(endFrames - startFrames, 1);
                if (startFrames > cursorFrames) {
                    id gap = SpliceKitCaption_newGapComponent(CMTimeMake((startFrames - cursorFrames) * fdN, fdD), frame);
                    if (!gap) return @"Failed to create gap component";
                    ((void (*)(id, SEL, id))objc_msgSend)(storyline, addContainedSel, gap);
                }

                NSNumber *activeWordIndex = entry[@"activeWordIndex"];
                NSArray *displayWords = entry[@"words"];
                NSAttributedString *styledText = activeWordIndex && displayWords.count > 0
                    ? SpliceKitCaption_makeHighlightedGeneratorAttributedStringFromWords(displayWords, activeWordIndex.unsignedIntegerValue, s)
                    : SpliceKitCaption_makeGeneratorAttributedString(text, s);
                styledText = SpliceKitCaption_mergeAttributedTextWithTemplate(styledText, templateAttrs);
                styledText = SpliceKitCaption_normalizeEffectText(effect, styledText);
                ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(effect, setTextSel, styledText, 0);
                ((void (*)(id, SEL))objc_msgSend)(effect, saveTextSel);

                id title = SpliceKit_copyTitle(prototype, CMTimeMake(durationFrames * fdN, fdD));
                if (!title) return @"Failed to copy a caption title";
                ((void (*)(id, SEL, id))objc_msgSend)(storyline, addContainedSel, title);
                cursorFrames = startFrames + durationFrames;
                titleCount++;
            }

            NSString *connectError = SpliceKit_connectTimelineItem(sequence, root, storyline, kCMTimeZero);
            if (!connectError) connectedStoryline = storyline;
            return connectError;
        });

        if (!error) verification = SpliceKitCaption_storylineVerification(connectedStoryline);
    });

    if (error) return @{@"error": error};

    SpliceKit_log(@"[Captions] Added %lu styled titles, verified %lu connected, removed %lu previous storylines",
                  (unsigned long)titleCount, [verification[@"connectedTitleCount"] unsignedLongValue],
                  (unsigned long)removedExistingCaptionCollections);
    NSMutableDictionary *result = [@{
        @"status": @"ok",
        @"insertedCount": @(titleCount),
        @"message": [NSString stringWithFormat:@"Added %lu captions to timeline", (unsigned long)titleCount],
        @"importMethod": @"directStoryline",
        @"textAppliedCount": @(titleCount),
        @"verification": verification,
    } mutableCopy];
    if (removedExistingCaptionCollections > 0) {
        result[@"removedExistingCaptionCollections"] = @(removedExistingCaptionCollections);
    }
    if (needsPosition) {
        result[@"positionApplied"] = @(titleCount);
        result[@"positionY"] = @(yOffset);
    }
    return result;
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

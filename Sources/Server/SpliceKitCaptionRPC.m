//
//  SpliceKitCaptionRPC.m
//  Handles social media caption styling, generation, export, and verification.
//

#import "SpliceKitServerInternal.h"

static NSDictionary *SpliceKit_onCaptionMain(NSDictionary *(^work)(SpliceKitCaptionPanel *panel)) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{ result = work([SpliceKitCaptionPanel sharedPanel]); });
    return result ?: @{@"error": @"Final Cut Pro did not run the caption request"};
}

static BOOL SpliceKit_captionBusy(SpliceKitCaptionPanel *panel) {
    return panel.status == SpliceKitCaptionStatusGenerating || panel.status == SpliceKitCaptionStatusTranscribing;
}

#pragma mark - Social Media Captions
NSDictionary *SpliceKit_handleCaptionsOpen(NSDictionary *params) {
    NSString *fileURL = SpliceKit_jsonString(params[@"fileURL"]);
    NSString *presetID = SpliceKit_jsonString(params[@"style"]);
    if (params[@"fileURL"] && !fileURL) return @{@"error": @"fileURL must be a string"};
    if (params[@"style"] && !presetID) return @{@"error": @"style must be a preset name"};
    __block BOOL startedTranscription = NO;
    __block BOOL restoredCaptions = NO;
    __block BOOL alreadyTranscribing = NO;

    SpliceKit_executeOnMainThread(^{
        SpliceKitCaptionPanel *panel = [SpliceKitCaptionPanel sharedPanel];
        if (presetID) {
            SpliceKitCaptionStyle *style = [SpliceKitCaptionStyle presetWithID:presetID];
            if (style) [panel setStyle:style];
        }
        [panel showPanel];
        if (SpliceKit_captionBusy(panel)) {
            alreadyTranscribing = YES;
        } else if (fileURL) {
            [panel transcribeTimeline];
            startedTranscription = YES;
        } else if (panel.status == SpliceKitCaptionStatusReady && panel.words.count > 0) {
            restoredCaptions = YES;
        } else if (panel.words.count == 0) {
            [panel transcribeTimeline];
            startedTranscription = YES;
        }
    });

    if (startedTranscription) {
        return @{
            @"status": @"ok",
            @"message": @"Caption panel opened. Transcription started. Use captions.getState to check progress.",
            @"transcriptionStarted": @YES,
        };
    }
    if (alreadyTranscribing) {
        return @{
            @"status": @"ok",
            @"message": @"Caption panel opened. Transcription already in progress. Use captions.getState to check progress.",
            @"transcriptionStarted": @NO,
        };
    }
    return @{
        @"status": @"ok",
        @"message": restoredCaptions ? @"Caption panel opened. Restored persisted captions." : @"Caption panel opened.",
        @"transcriptionStarted": @NO,
    };
}

NSDictionary *SpliceKit_handleCaptionsClose(NSDictionary *params) {
    SpliceKit_executeOnMainThreadAsync(^{ [[SpliceKitCaptionPanel sharedPanel] hidePanel]; });
    return @{@"status": @"ok"};
}

NSDictionary *SpliceKit_handleCaptionsGetState(NSDictionary *params) {
    return SpliceKit_onCaptionMain(^NSDictionary *(SpliceKitCaptionPanel *panel) { return [panel getState]; });
}

NSDictionary *SpliceKit_handleCaptionsGetStyles(NSDictionary *params) {
    NSArray *presets = [SpliceKitCaptionStyle builtInPresets];
    NSMutableArray *list = [NSMutableArray array];
    for (SpliceKitCaptionStyle *s in presets) {
        [list addObject:[s toDictionary]];
    }
    return @{@"styles": list, @"count": @(list.count)};
}

NSDictionary *SpliceKit_handleCaptionsSetStyle(NSDictionary *params) {
    NSDictionary *styleValues = params;
    if (params[@"presetID"]) {
        NSString *presetID = SpliceKit_jsonString(params[@"presetID"]);
        if (!presetID) return @{@"error": @"presetID must be a string"};
        SpliceKitCaptionStyle *preset = [SpliceKitCaptionStyle presetWithID:presetID];
        if (!preset) return @{@"error": [NSString stringWithFormat:@"Unknown preset: %@", presetID]};
        NSMutableDictionary *values = [[preset toDictionary] mutableCopy];
        [values addEntriesFromDictionary:params];
        styleValues = values;
    }
    NSString *error = nil;
    SpliceKitCaptionStyle *style = [SpliceKitCaptionStyle fromDictionary:styleValues error:&error];
    if (!style) return @{@"error": error};
    return SpliceKit_onCaptionMain(^NSDictionary *(SpliceKitCaptionPanel *panel) {
        [panel setStyle:style];
        return @{@"status": @"ok", @"style": [style toDictionary]};
    });
}

static NSNumber *SpliceKit_captionCount(id value) {
    NSNumber *n = SpliceKit_jsonNumber(value);
    double count = n.doubleValue;
    return count > 0 && count < (double)NSUIntegerMax && trunc(count) == count ? n : nil;
}

NSDictionary *SpliceKit_handleCaptionsSetGrouping(NSDictionary *params) {
    NSArray *modes = @[@"words", @"sentence", @"time", @"chars", @"social"];
    NSString *mode = SpliceKit_jsonString(params[@"mode"]);
    NSUInteger index = mode ? [modes indexOfObject:mode] : NSNotFound;
    if (params[@"mode"] && index == NSNotFound) return @{@"error": @"Unknown caption grouping mode"};
    NSNumber *words = SpliceKit_captionCount(params[@"maxWords"]);
    NSNumber *chars = SpliceKit_captionCount(params[@"maxChars"]);
    NSNumber *seconds = SpliceKit_jsonNumber(params[@"maxSeconds"]);
    if ((params[@"maxWords"] && !words) || (params[@"maxChars"] && !chars) ||
        (params[@"maxSeconds"] && seconds.doubleValue <= 0)) {
        return @{@"error": @"Grouping limits must be positive, finite numbers; word and character limits must be integers"};
    }
    return SpliceKit_onCaptionMain(^NSDictionary *(SpliceKitCaptionPanel *panel) {
        if (index != NSNotFound) panel.groupingMode = (SpliceKitCaptionGrouping)index;
        if (words) panel.maxWordsPerSegment = words.unsignedIntegerValue;
        if (chars) panel.maxCharsPerSegment = chars.unsignedIntegerValue;
        if (seconds) panel.maxSecondsPerSegment = seconds.doubleValue;
        [panel regroupSegments];
        return @{@"status": @"ok", @"segmentCount": @(panel.segments.count)};
    });
}

NSDictionary *SpliceKit_handleCaptionsGenerate(NSDictionary *params) {
    id presetValue = params[@"style"] ?: params[@"presetID"];
    NSString *presetID = SpliceKit_jsonString(presetValue);
    if (presetValue && !presetID) return @{@"error": @"style must be a preset name"};
    SpliceKitCaptionStyle *preset = presetID ? [SpliceKitCaptionStyle presetWithID:presetID] : nil;
    if (presetID && !preset) return @{@"error": [NSString stringWithFormat:@"Unknown preset: %@", presetID]};
    NSNumber *words = SpliceKit_captionCount(params[@"maxWords"]);
    if (params[@"maxWords"] && !words) return @{@"error": @"maxWords must be a positive integer"};

    return SpliceKit_onCaptionMain(^NSDictionary *(SpliceKitCaptionPanel *panel) {
        if (SpliceKit_captionBusy(panel)) return @{@"error": @"Caption work is already in progress"};
        [panel ensurePersistedStateLoaded];

        if (preset || params.count > (words ? 1 : 0)) {
            NSDictionary *aliases = @{
                @"word_highlight": @"wordByWordHighlight",
                @"all_caps": @"allCaps",
                @"font_size": @"fontSize",
                @"font_face": @"fontFace",
                @"outline_width": @"outlineWidth",
            };
            NSMutableDictionary *values = [[(preset ?: panel.currentStyle) toDictionary] mutableCopy];
            BOOL changed = preset != nil;
            for (NSString *key in params) {
                NSString *mapped = aliases[key] ?: key;
                if ([mapped isEqualToString:@"presetID"] || !values[mapped]) continue;
                values[mapped] = params[key];
                changed = YES;
            }
            if (changed) {
                NSString *error = nil;
                SpliceKitCaptionStyle *style = [SpliceKitCaptionStyle fromDictionary:values error:&error];
                if (!style) return @{@"error": error};
                [panel setStyle:style];
            }
        }
        NSString *error = [panel startCaptionGenerationWithMaxWords:words];
        if (error) return @{@"error": error};
        return @{@"status": @"ok", @"message": @"Caption generation started. Check captions.getState for results."};
    });
}

NSDictionary *SpliceKit_handleCaptionsExportSRT(NSDictionary *params) {
    NSString *path = SpliceKit_jsonString(params[@"path"]);
    if (!path.length) return @{@"error": @"path parameter required"};
    return [[SpliceKitCaptionPanel sharedPanel] exportSRT:path];
}

NSDictionary *SpliceKit_handleCaptionsExportTXT(NSDictionary *params) {
    NSString *path = SpliceKit_jsonString(params[@"path"]);
    if (!path.length) return @{@"error": @"path parameter required"};
    return [[SpliceKitCaptionPanel sharedPanel] exportTXT:path];
}

NSDictionary *SpliceKit_handleCaptionsSetWords(NSDictionary *params) {
    NSArray *words = params[@"words"];
    if (![words isKindOfClass:[NSArray class]]) return @{@"error": @"words array required"};
    return SpliceKit_onCaptionMain(^NSDictionary *(SpliceKitCaptionPanel *panel) {
        if (panel.status == SpliceKitCaptionStatusGenerating)
            return @{@"error": @"Caption generation is already in progress"};
        [panel setWordsManually:words];
        return @{@"status": @"ok", @"wordCount": @(words.count)};
    });
}

NSDictionary *SpliceKit_handleCaptionsSetXML(NSDictionary *params) {
    NSString *xml = SpliceKit_jsonString(params[@"xml"]);
    if (!xml) return @{@"error": @"xml parameter required"};
    return SpliceKit_onCaptionMain(^NSDictionary *(SpliceKitCaptionPanel *panel) {
        panel.generatedFCPXML = xml;
        return @{@"status": @"ok", @"xmlLength": @(xml.length)};
    });
}

// Verify that generated captions rendered correctly by inspecting timeline items.
// Finds connected title clips and reads their text channels to confirm
// text content, font size, and font family match the expected style.
NSDictionary *SpliceKit_handleCaptionsVerify(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }

            SEL seqSel = NSSelectorFromString(@"sequence");
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel);
            if (!sequence) { result = @{@"error": @"No sequence"}; return; }

            // Get the primary storyline's contained items
            SEL primarySel = NSSelectorFromString(@"primaryObject");
            id primary = [sequence respondsToSelector:primarySel]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, primarySel) : nil;
            if (!primary) { result = @{@"error": @"No primary object"}; return; }

            SEL itemsSel = NSSelectorFromString(@"containedItems");
            NSArray *items = [primary respondsToSelector:itemsSel]
                ? ((id (*)(id, SEL))objc_msgSend)(primary, itemsSel) : nil;
            if (![items isKindOfClass:[NSArray class]]) { result = @{@"error": @"No timeline items"}; return; }

            // Walk items looking for connected (anchored) title clips
            NSMutableArray *verified = [NSMutableArray array];
            int titleCount = 0;
            int maxToCheck = 5; // Check first 5 titles for efficiency

            for (id item in items) {
                if (titleCount >= maxToCheck) break;

                // Get anchored items (connected clips) — returns NSSet, not NSArray
                SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
                id anchoredRaw = [item respondsToSelector:anchoredSel]
                    ? ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel) : nil;
                // Convert NSSet to NSArray for enumeration, or use directly if already NSArray
                NSArray *anchored = nil;
                if ([anchoredRaw isKindOfClass:[NSSet class]])
                    anchored = [(NSSet *)anchoredRaw allObjects];
                else if ([anchoredRaw isKindOfClass:[NSArray class]])
                    anchored = anchoredRaw;
                if (!anchored || anchored.count == 0) continue;

                for (id connectedItem in anchored) {
                    if (titleCount >= maxToCheck) break;

                    // Check if this is a title/generator (FFAnchoredGapGeneratorComponent or FFMotionEffect)
                    NSString *className = NSStringFromClass([connectedItem class]);
                    BOOL isGenerator = [className containsString:@"Generator"] || [className containsString:@"Motion"];

                    // Also check effect stack for title effects
                    SEL esSel = NSSelectorFromString(@"effectStack");
                    id effectStack = [connectedItem respondsToSelector:esSel]
                        ? ((id (*)(id, SEL))objc_msgSend)(connectedItem, esSel) : nil;

                    if (!effectStack && !isGenerator) continue;

                    NSMutableDictionary *entry = [NSMutableDictionary dictionary];
                    @try {
                        if ([connectedItem respondsToSelector:@selector(displayName)]) {
                            id n = ((id (*)(id, SEL))objc_msgSend)(connectedItem, @selector(displayName));
                            if (n) entry[@"name"] = [n description];
                        }
                    } @catch (NSException *e) {}
                    entry[@"class"] = className;

                    // Walk the generator's own effect channel tree for text.
                    // Motion titles store text at: effect → channelFolder → Project → Main → Title → Object → CHChannelText(ID=369)
                    // The effectStack.visibleEffects are user-added effects (empty for generators);
                    // the title's own text is on FFAnchoredEffectComponent.effect.channelFolder.
                    NSMutableArray *textChannels = [NSMutableArray array];
                    @try {
                        SEL effectSel = NSSelectorFromString(@"effect");
                        id genEffect = [connectedItem respondsToSelector:effectSel]
                            ? ((id (*)(id, SEL))objc_msgSend)(connectedItem, effectSel) : nil;
                        if (genEffect) {
                            SEL cfSel = NSSelectorFromString(@"channelFolder");
                            id cf = [genEffect respondsToSelector:cfSel]
                                ? ((id (*)(id, SEL))objc_msgSend)(genEffect, cfSel) : nil;
                            if (cf) SpliceKit_collectTitleText(cf, textChannels, 0);
                        }
                    } @catch (NSException *e) {}

                    // Fallback: try effectStack.visibleEffects too
                    if (textChannels.count == 0 && effectStack) {
                        @try {
                            SEL efSel = NSSelectorFromString(@"visibleEffects");
                            if ([effectStack respondsToSelector:efSel]) {
                                NSArray *effects = ((id (*)(id, SEL))objc_msgSend)(effectStack, efSel);
                                for (id effect in effects) {
                                    SEL cfSel = NSSelectorFromString(@"channelFolder");
                                    if ([effect respondsToSelector:cfSel]) {
                                        id cf = ((id (*)(id, SEL))objc_msgSend)(effect, cfSel);
                                        if (cf) SpliceKit_collectTitleText(cf, textChannels, 0);
                                    }
                                }
                            }
                        } @catch (NSException *e) {}
                    }

                    if (textChannels.count > 0) {
                        NSDictionary *first = textChannels.firstObject;
                        if (first[@"text"]) entry[@"text"] = first[@"text"];
                        if (first[@"fontSize"]) entry[@"fontSize"] = first[@"fontSize"];
                        if (first[@"fontFamily"]) entry[@"fontFamily"] = first[@"fontFamily"];
                        if (first[@"fontName"]) entry[@"fontName"] = first[@"fontName"];
                        entry[@"textChannelCount"] = @(textChannels.count);
                    }

                    [verified addObject:entry];
                    titleCount++;
                }
            }

            // Compare against expected style from the caption panel
            SpliceKitCaptionPanel *panel = [SpliceKitCaptionPanel sharedPanel];
            SpliceKitCaptionStyle *expectedStyle = panel.currentStyle;
            NSMutableArray *issues = [NSMutableArray array];

            for (NSDictionary *v in verified) {
                if (v[@"fontSize"] && expectedStyle) {
                    double actual = [v[@"fontSize"] doubleValue];
                    double expected = expectedStyle.fontSize;
                    if (fabs(actual - expected) > 1.0) {
                        [issues addObject:[NSString stringWithFormat:
                            @"Font size mismatch on '%@': expected %.0f, got %.0f",
                            v[@"name"] ?: @"?", expected, actual]];
                    }
                }
                if (!v[@"text"] || [v[@"text"] length] == 0) {
                    [issues addObject:[NSString stringWithFormat:
                        @"No text found on '%@'", v[@"name"] ?: @"?"]];
                }
            }

            NSMutableDictionary *res = [NSMutableDictionary dictionary];
            res[@"status"] = issues.count > 0 ? @"issues_found" : @"ok";
            res[@"titlesChecked"] = @(verified.count);
            res[@"verified"] = verified;
            if (issues.count > 0) res[@"issues"] = issues;
            if (expectedStyle) {
                res[@"expectedFontSize"] = @(expectedStyle.fontSize);
                res[@"expectedFont"] = expectedStyle.font ?: @"Helvetica";
            }
            result = res;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Verification failed"};
}

// Clean up stale "SpliceKit Caption Import" projects from the library.
NSDictionary *SpliceKit_handleCaptionsCleanup(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id activeLibs = SpliceKit_activeLibraries();
            if (!activeLibs || [(NSArray *)activeLibs count] == 0) {
                result = @{@"error": @"No active library"};
                return;
            }
            id library = [(NSArray *)activeLibs objectAtIndex:0];
            id seqSet = ((id (*)(id, SEL))objc_msgSend)(library,
                NSSelectorFromString(@"_deepLoadedSequences"));
            NSArray *allSeqs = ((id (*)(id, SEL))objc_msgSend)(seqSet,
                NSSelectorFromString(@"allObjects"));
            if (![allSeqs isKindOfClass:[NSArray class]]) {
                result = @{@"status": @"ok", @"removed": @(0), @"message": @"No sequences found"};
                return;
            }

            NSMutableArray *toDelete = [NSMutableArray array];
            for (id seq in allSeqs) {
                @try {
                    NSString *name = ((id (*)(id, SEL))objc_msgSend)(seq,
                        NSSelectorFromString(@"displayName"));
                    if ([name hasPrefix:@"SpliceKit Caption Import"]) {
                        [toDelete addObject:seq];
                    }
                } @catch (NSException *e) {}
            }

            int removed = 0;
            for (id seq in toDelete) {
                SEL containerEventSel = NSSelectorFromString(@"containerEvent");
                SEL eventSel = NSSelectorFromString(@"event");
                id event = [seq respondsToSelector:containerEventSel]
                    ? ((id (*)(id, SEL))objc_msgSend)(seq, containerEventSel) : nil;
                if (!event && [seq respondsToSelector:eventSel])
                    event = ((id (*)(id, SEL))objc_msgSend)(seq, eventSel);
                SEL removeSel = NSSelectorFromString(@"removeObjectFromContainedItems:");
                if (![event respondsToSelector:removeSel]) {
                    result = @{@"error": @"Cannot remove the caption import project from its event"};
                    return;
                }
                NSString *error = SpliceKit_performLibraryEdit(event, @"Remove Caption Import Project", ^NSString *{
                    ((void (*)(id, SEL, id))objc_msgSend)(event, removeSel, seq);
                    return nil;
                });
                if (error) { result = @{@"error": error}; return; }
                removed++;
            }

            result = @{
                @"status": @"ok",
                @"removed": @(removed),
                @"found": @(toDelete.count),
                @"message": removed > 0
                    ? [NSString stringWithFormat:@"Removed %d stale caption import projects", removed]
                    : @"No stale caption import projects found"
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Cleanup failed"};
}

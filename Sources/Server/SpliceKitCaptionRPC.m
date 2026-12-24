//
//  SpliceKitCaptionRPC.m
//  transcript.*, captions.* and nativeCaptions.* handlers.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Transcript Handlers
//
// These proxy calls to SpliceKitTranscriptPanel for text-based editing.
// The transcript panel does the heavy lifting — transcribing audio, managing
// word/silence data, and performing timeline edits when words are deleted/moved.
// Most handlers just forward parameters and return the panel's result.
//
NSDictionary *SpliceKit_handleTranscriptOpen(NSDictionary *params) {
    NSString *fileURL = params[@"fileURL"];
    BOOL forceRetranscribe = [params[@"forceRetranscribe"] boolValue];
    __block BOOL startedTranscription = NO;
    __block BOOL restoredTranscript = NO;
    __block BOOL alreadyTranscribing = NO;

    SpliceKit_executeOnMainThread(^{
        SpliceKitTranscriptPanel *panel = [SpliceKitTranscriptPanel sharedPanel];
        [panel showPanel];

        if (fileURL) {
            NSURL *url = [NSURL fileURLWithPath:fileURL];
            double timelineStart = [params[@"timelineStart"] doubleValue];
            double trimStart = [params[@"trimStart"] doubleValue];
            double trimDuration = [params[@"trimDuration"] doubleValue] ?: HUGE_VAL;
            [panel transcribeFromURL:url timelineStart:timelineStart trimStart:trimStart trimDuration:trimDuration];
            startedTranscription = YES;
        } else if (!forceRetranscribe && panel.status == SpliceKitTranscriptStatusReady && panel.words.count > 0) {
            restoredTranscript = YES;
        } else if (!forceRetranscribe && panel.status == SpliceKitTranscriptStatusTranscribing) {
            alreadyTranscribing = YES;
        } else {
            [panel transcribeTimeline];
            startedTranscription = YES;
        }
    });

    if (startedTranscription) {
        return @{
            @"status": @"ok",
            @"message": @"Transcript panel opened. Transcription started. Use transcript.getState to check progress.",
            @"transcriptionStarted": @YES,
        };
    }
    if (alreadyTranscribing) {
        return @{
            @"status": @"ok",
            @"message": @"Transcript panel opened. Transcription already in progress. Use transcript.getState to check progress.",
            @"transcriptionStarted": @NO,
        };
    }
    return @{
        @"status": @"ok",
        @"message": restoredTranscript ? @"Transcript panel opened. Restored persisted transcript." : @"Transcript panel opened.",
        @"transcriptionStarted": @NO,
    };
}

NSDictionary *SpliceKit_handleTranscriptClose(NSDictionary *params) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [[SpliceKitTranscriptPanel sharedPanel] hidePanel];
    });
    return @{@"status": @"ok"};
}

NSDictionary *SpliceKit_handleTranscriptGetState(NSDictionary *params) {
    // Check for project switch before returning state — ensures stale transcript
    // from a previous project is cleared/replaced with the current project's data.
    SpliceKitTranscriptPanel *panel = [SpliceKitTranscriptPanel sharedPanel];
    if (panel.status != SpliceKitTranscriptStatusTranscribing) {
        SpliceKit_executeOnMainThread(^{
            [panel ensurePersistedStateLoaded];
        });
    }
    return [panel getState] ?: @{@"status": @"idle"};
}

NSDictionary *SpliceKit_handleTranscriptDeleteWords(NSDictionary *params) {
    NSUInteger startIndex = [params[@"startIndex"] unsignedIntegerValue];
    NSUInteger count = [params[@"count"] unsignedIntegerValue];
    if (count == 0) return @{@"error": @"count must be > 0"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        result = [[SpliceKitTranscriptPanel sharedPanel] deleteWordsFromIndex:startIndex count:count];
    });
    return result ?: @{@"error": @"Operation failed"};
}

NSDictionary *SpliceKit_handleTranscriptMoveWords(NSDictionary *params) {
    NSUInteger startIndex = [params[@"startIndex"] unsignedIntegerValue];
    NSUInteger count = [params[@"count"] unsignedIntegerValue];
    NSUInteger destIndex = [params[@"destIndex"] unsignedIntegerValue];
    if (count == 0) return @{@"error": @"count must be > 0"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        result = [[SpliceKitTranscriptPanel sharedPanel] moveWordsFromIndex:startIndex count:count toIndex:destIndex];
    });
    return result ?: @{@"error": @"Operation failed"};
}

NSDictionary *SpliceKit_handleTranscriptSearch(NSDictionary *params) {
    NSString *query = params[@"query"];
    if (!query || query.length == 0) return @{@"error": @"query is required"};

    return [[SpliceKitTranscriptPanel sharedPanel] searchTranscript:query] ?: @{@"error": @"Search failed"};
}

NSDictionary *SpliceKit_handleTranscriptDeleteSilences(NSDictionary *params) {
    double minDuration = [params[@"minDuration"] doubleValue]; // 0 = delete all

    __block NSDictionary *result = nil;
    result = [[SpliceKitTranscriptPanel sharedPanel] deleteSilencesLongerThan:minDuration];
    return result ?: @{@"error": @"Operation failed"};
}

NSDictionary *SpliceKit_handleTranscriptSetSilenceThreshold(NSDictionary *params) {
    double threshold = [params[@"threshold"] doubleValue];
    if (threshold <= 0) return @{@"error": @"threshold must be > 0"};

    SpliceKitTranscriptPanel *panel = [SpliceKitTranscriptPanel sharedPanel];
    panel.silenceThreshold = threshold;
    [panel redetectSilencesAndRefreshUI];

    return @{@"status": @"ok", @"silenceThreshold": @(threshold), @"silenceCount": @(panel.silences.count)};
}

NSDictionary *SpliceKit_handleTranscriptSetEngine(NSDictionary *params) {
    NSString *engineName = params[@"engine"];
    if (!engineName) return @{@"error": @"engine is required ('fcpNative', 'appleSpeech', 'parakeetV3', 'parakeetV2', 'whisperLargeV3Turbo', 'whisperLargeV3')"};

    SpliceKitTranscriptPanel *panel = [SpliceKitTranscriptPanel sharedPanel];
    if ([engineName isEqualToString:@"fcpNative"]) {
        panel.engine = SpliceKitTranscriptEngineFCPNative;
    } else if ([engineName isEqualToString:@"appleSpeech"]) {
        panel.engine = SpliceKitTranscriptEngineAppleSpeech;
    } else if ([engineName isEqualToString:@"parakeetV3"] || [engineName isEqualToString:@"parakeet"]) {
        panel.engine = SpliceKitTranscriptEngineParakeet;
        panel.parakeetModelVersion = @"v3";
    } else if ([engineName isEqualToString:@"parakeetV2"]) {
        panel.engine = SpliceKitTranscriptEngineParakeet;
        panel.parakeetModelVersion = @"v2";
    } else {
        return @{@"error": @"Unknown engine. Use 'fcpNative', 'appleSpeech', 'parakeetV3', 'parakeetV2', 'whisperLargeV3Turbo', or 'whisperLargeV3'"};
    }
    return @{@"status": @"ok", @"engine": engineName};
}

NSDictionary *SpliceKit_handleTranscriptSetSpeaker(NSDictionary *params) {
    NSString *speaker = params[@"speaker"];
    NSUInteger startIndex = [params[@"startIndex"] unsignedIntegerValue];
    NSUInteger count = [params[@"count"] unsignedIntegerValue];
    if (!speaker || speaker.length == 0) return @{@"error": @"speaker name is required"};
    if (count == 0) return @{@"error": @"count must be > 0"};

    [[SpliceKitTranscriptPanel sharedPanel] setSpeaker:speaker forWordsFrom:startIndex count:count];
    return @{@"status": @"ok", @"speaker": speaker, @"startIndex": @(startIndex), @"count": @(count)};
}

#pragma mark - Social Media Captions
//
// Handlers for the social captions panel — word-by-word highlighted titles
// generated as FCPXML and imported into the timeline. The caption panel does
// the heavy lifting; these handlers just proxy parameters through.
//
NSDictionary *SpliceKit_handleCaptionsOpen(NSDictionary *params) {
    NSString *fileURL = params[@"fileURL"];
    NSString *presetID = params[@"style"];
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
        if (fileURL) {
            [panel transcribeTimeline];
            startedTranscription = YES;
        } else if (panel.status == SpliceKitCaptionStatusReady && panel.words.count > 0) {
            restoredCaptions = YES;
        } else if (panel.status == SpliceKitCaptionStatusTranscribing) {
            alreadyTranscribing = YES;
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
    dispatch_async(dispatch_get_main_queue(), ^{
        [[SpliceKitCaptionPanel sharedPanel] hidePanel];
    });
    return @{@"status": @"ok"};
}

NSDictionary *SpliceKit_handleCaptionsGetState(NSDictionary *params) {
    return [[SpliceKitCaptionPanel sharedPanel] getState] ?: @{@"status": @"idle"};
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
    NSString *presetID = params[@"presetID"];
    SpliceKitCaptionStyle *style = nil;

    if (presetID) {
        style = [SpliceKitCaptionStyle presetWithID:presetID];
        if (!style) return @{@"error": [NSString stringWithFormat:@"Unknown preset: %@", presetID]};
        // Merge all params as overrides on top of the preset
        NSMutableDictionary *merged = [[style toDictionary] mutableCopy];
        for (NSString *key in params) {
            if (![key isEqualToString:@"presetID"]) merged[key] = params[key];
        }
        style = [SpliceKitCaptionStyle fromDictionary:merged];
    } else {
        style = [SpliceKitCaptionStyle fromDictionary:params];
    }

    [[SpliceKitCaptionPanel sharedPanel] setStyle:style];
    return @{@"status": @"ok", @"style": [style toDictionary]};
}

NSDictionary *SpliceKit_handleCaptionsSetGrouping(NSDictionary *params) {
    SpliceKitCaptionPanel *panel = [SpliceKitCaptionPanel sharedPanel];
    NSString *mode = params[@"mode"];
    if ([mode isEqualToString:@"words"]) panel.groupingMode = SpliceKitCaptionGroupingByWordCount;
    else if ([mode isEqualToString:@"sentence"]) panel.groupingMode = SpliceKitCaptionGroupingBySentence;
    else if ([mode isEqualToString:@"time"]) panel.groupingMode = SpliceKitCaptionGroupingByTime;
    else if ([mode isEqualToString:@"chars"]) panel.groupingMode = SpliceKitCaptionGroupingByCharCount;
    else if ([mode isEqualToString:@"social"]) panel.groupingMode = SpliceKitCaptionGroupingSocial;

    if (params[@"maxWords"]) panel.maxWordsPerSegment = [params[@"maxWords"] unsignedIntegerValue];
    if (params[@"maxChars"]) panel.maxCharsPerSegment = [params[@"maxChars"] unsignedIntegerValue];
    if (params[@"maxSeconds"]) panel.maxSecondsPerSegment = [params[@"maxSeconds"] doubleValue];

    [panel regroupSegments];
    return @{@"status": @"ok", @"segmentCount": @(panel.segments.count)};
}

NSDictionary *SpliceKit_handleCaptionsGenerate(NSDictionary *params) {
    SpliceKitCaptionPanel *panel = [SpliceKitCaptionPanel sharedPanel];

    // Support one-shot: set style + grouping + generate in one call
    if (params[@"style"] || params[@"presetID"]) {
        NSString *pid = params[@"style"] ?: params[@"presetID"];
        SpliceKitCaptionStyle *style = [SpliceKitCaptionStyle presetWithID:pid];
        if (style) {
            // Apply overrides via serialization round-trip.
            // Map MCP param names to style dict keys.
            NSDictionary *keyMap = @{
                @"word_highlight": @"wordByWordHighlight",
                @"all_caps": @"allCaps",
                @"font_size": @"fontSize",
                @"font_face": @"fontFace",
                @"outline_width": @"outlineWidth",
            };
            NSMutableDictionary *merged = [[style toDictionary] mutableCopy];
            for (NSString *key in params) {
                if ([key isEqualToString:@"style"] || [key isEqualToString:@"presetID"] ||
                    [key isEqualToString:@"maxWords"]) continue;
                NSString *mappedKey = keyMap[key] ?: key;
                merged[mappedKey] = params[key];
            }
            style = [SpliceKitCaptionStyle fromDictionary:merged];
            [panel setStyle:style];
        }
    }
    if (params[@"maxWords"]) {
        panel.maxWordsPerSegment = [params[@"maxWords"] unsignedIntegerValue];
        [panel regroupSegments];
    }

    // Run on background thread — generateCaptions touches FCP on the main thread
    // as needed, then stores the final result on the caption panel for getState.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *genResult = [panel generateCaptions];
        SpliceKit_log(@"[Captions] Generate result: %@", genResult);
    });
    return @{@"status": @"ok", @"message": @"Caption generation started. Check captions.getState for results."};
}

NSDictionary *SpliceKit_handleCaptionsExportSRT(NSDictionary *params) {
    NSString *path = params[@"path"];
    if (!path) return @{@"error": @"path parameter required"};
    return [[SpliceKitCaptionPanel sharedPanel] exportSRT:path];
}

NSDictionary *SpliceKit_handleCaptionsExportTXT(NSDictionary *params) {
    NSString *path = params[@"path"];
    if (!path) return @{@"error": @"path parameter required"};
    return [[SpliceKitCaptionPanel sharedPanel] exportTXT:path];
}

NSDictionary *SpliceKit_handleCaptionsSetWords(NSDictionary *params) {
    NSArray *wordDicts = params[@"words"];
    if (!wordDicts || ![wordDicts isKindOfClass:[NSArray class]])
        return @{@"error": @"words array required"};
    [[SpliceKitCaptionPanel sharedPanel] setWordsManually:wordDicts];
    return @{@"status": @"ok", @"wordCount": @(wordDicts.count)};
}

NSDictionary *SpliceKit_handleCaptionsSetXML(NSDictionary *params) {
    NSString *xml = params[@"xml"];
    if (!xml) return @{@"error": @"xml parameter required"};
    SpliceKitCaptionPanel *panel = [SpliceKitCaptionPanel sharedPanel];
    panel.generatedFCPXML = xml;
    return @{@"status": @"ok", @"xmlLength": @(xml.length)};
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
                @try {
                    SEL containerEventSel = NSSelectorFromString(@"containerEvent");
                    SEL eventSel = NSSelectorFromString(@"event");
                    id event = nil;
                    if ([seq respondsToSelector:containerEventSel])
                        event = ((id (*)(id, SEL))objc_msgSend)(seq, containerEventSel);
                    else if ([seq respondsToSelector:eventSel])
                        event = ((id (*)(id, SEL))objc_msgSend)(seq, eventSel);
                    if (event) {
                        SEL removeSel = NSSelectorFromString(@"removeObjectFromContainedItems:");
                        if ([event respondsToSelector:removeSel]) {
                            ((void (*)(id, SEL, id))objc_msgSend)(event, removeSel, seq);
                            removed++;
                        }
                    }
                } @catch (NSException *e) {}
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

#pragma mark - Native Captions (FFAnchoredCaption)
NSDictionary *SpliceKit_handleNativeCaptionsGenerate(NSDictionary *params) {
    SpliceKitCaptionPanel *panel = [SpliceKitCaptionPanel sharedPanel];

    // Apply grouping mode if specified
    NSString *grouping = params[@"grouping"] ?: @"word";
    if ([grouping isEqualToString:@"word"]) {
        panel.groupingMode = SpliceKitCaptionGroupingByWordCount;
        panel.maxWordsPerSegment = 1;
    } else if ([grouping isEqualToString:@"phrase"] || [grouping isEqualToString:@"sentence"]) {
        panel.groupingMode = SpliceKitCaptionGroupingBySentence;
    } else if ([grouping hasPrefix:@"group:"]) {
        NSInteger n = [[grouping substringFromIndex:6] integerValue];
        panel.groupingMode = SpliceKitCaptionGroupingByWordCount;
        panel.maxWordsPerSegment = MAX(n, 1);
    } else if ([grouping hasPrefix:@"time:"]) {
        double s = [[grouping substringFromIndex:5] doubleValue];
        panel.groupingMode = SpliceKitCaptionGroupingByTime;
        panel.maxSecondsPerSegment = MAX(s, 0.1);
    } else if ([grouping isEqualToString:@"social"]) {
        panel.groupingMode = SpliceKitCaptionGroupingSocial;
    } else {
        // Default: word-by-word
        panel.groupingMode = SpliceKitCaptionGroupingByWordCount;
        panel.maxWordsPerSegment = 1;
    }

    // Also accept explicit maxWords / maxSeconds overrides
    if (params[@"maxWords"]) {
        panel.maxWordsPerSegment = MAX([params[@"maxWords"] unsignedIntegerValue], 1);
    }
    if (params[@"maxSeconds"]) {
        panel.maxSecondsPerSegment = MAX([params[@"maxSeconds"] doubleValue], 0.1);
    }

    NSString *language = params[@"language"] ?: @"en";
    NSString *format = params[@"format"] ?: @"ITT";

    return [panel generateNativeCaptions:language format:format];
}

NSDictionary *SpliceKit_handleNativeCaptionsVerify(NSDictionary *params) {
    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timelineModule = SpliceKit_getActiveTimelineModule();
            if (!timelineModule) {
                result = @{@"error": @"No active timeline module"};
                return;
            }
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timelineModule,
                NSSelectorFromString(@"sequence"));
            if (!sequence) {
                result = @{@"error": @"No sequence in timeline"};
                return;
            }

            NSMutableArray<NSDictionary *> *captionInfos = [NSMutableArray array];
            Class captionClass = NSClassFromString(@"FFAnchoredCaption");
            id primaryObject = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
            NSArray *items = ((id (*)(id, SEL))objc_msgSend)(primaryObject, @selector(containedItems));
            SEL anchoredSel = @selector(anchoredItems);
            SEL rangeSel = @selector(clippedRangeInContainerSpace:);
            SEL textSel = @selector(text);
            SEL displayNameSel = @selector(displayName);

            for (id item in items) {
                if (![item respondsToSelector:anchoredSel]) continue;
                id anchoredItems = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
                for (id caption in anchoredItems) {
                    if (![caption isKindOfClass:captionClass]) continue;

                    @try {
                        NSString *text = [caption respondsToSelector:textSel]
                            ? ((id (*)(id, SEL))objc_msgSend)(caption, textSel) : nil;
                        NSString *name = [caption respondsToSelector:displayNameSel]
                            ? ((id (*)(id, SEL))objc_msgSend)(caption, displayNameSel) : nil;

                        NSMutableDictionary *info = [NSMutableDictionary dictionary];
                        if (text) info[@"text"] = text;
                        if (name) info[@"displayName"] = name;
                        info[@"class"] = NSStringFromClass([caption class]);

                        if ([caption respondsToSelector:rangeSel]) {
                            @try {
                                CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(
                                    caption, rangeSel, primaryObject);
                                if (CMTIME_IS_NUMERIC(range.start)) {
                                    info[@"start"] = @(CMTimeGetSeconds(range.start));
                                }
                                if (CMTIME_IS_NUMERIC(range.duration)) {
                                    info[@"duration"] = @(CMTimeGetSeconds(range.duration));
                                }
                            } @catch (NSException *e) {
                                // Keep captions whose timing cannot be read in the primary storyline.
                            }
                        }

                        [captionInfos addObject:info];
                    } @catch (NSException *e) {
                        // Skip problematic items
                    }
                }
            }

            [captionInfos sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(
                    NSDictionary *left, NSDictionary *right) {
                NSNumber *leftStart = left[@"start"], *rightStart = right[@"start"];
                if (!leftStart) return rightStart ? NSOrderedDescending : NSOrderedSame;
                return rightStart ? [leftStart compare:rightStart] : NSOrderedAscending;
            }];

            result = @{
                @"status": @"ok",
                @"captionCount": @(captionInfos.count),
                @"captions": captionInfos,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result ?: @{@"error": @"Verification failed"};
}

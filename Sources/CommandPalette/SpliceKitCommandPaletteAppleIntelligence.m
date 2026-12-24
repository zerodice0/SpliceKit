//
//  SpliceKitCommandPaletteAppleIntelligence.m
//  Routes natural-language input to the selected engine and runs FoundationModels action-list requests.
//

#import "SpliceKitCommandPaletteInternal.h"

@implementation SpliceKitCommandPalette (AppleIntelligence)

#pragma mark - Apple Intelligence (FoundationModels)
//
// When the user types a natural language sentence and presses Tab, we ask
// Apple Intelligence (via FoundationModels framework) to figure out which
// commands to run. The LLM gets timeline context (clips, playhead, duration)
// and returns a JSON action list that we execute sequentially.
// Falls back to keyword matching when AI isn't available.
//
- (void)triggerAI:(NSString *)query {
    if (self.aiLoading) return;
    // Don't re-trigger if we already have results for this exact query
    if ([query isEqualToString:self.aiCompletedQuery] && self.aiResults.count > 0) return;

    self.aiLoading = YES;
    self.aiQuery = query;
    self.aiResults = nil;
    self.aiError = nil;
    [self.tableView reloadData];
    [self updateStatusLabel];
    [self updateHeroStageAnimated:YES];

    // Intercept repetitive patterns (all engines) — models can't reliably loop 40+ times
    if ([self handleRepeatPatternIfNeeded:query completion:^(NSString *summary, NSString *error) {
        self.aiLoading = NO;
        if (error) {
            self.aiError = error;
        } else {
            self.aiResults = @[@{@"type": @"gemma_summary", @"summary": summary}];
            self.aiCompletedQuery = query;
        }
        [self.tableView reloadData];
        [self updateStatusLabel];
        [self updateHeroStageAnimated:YES];
    }]) return;

    // Dispatch to Gemma 4 if selected
    if (self.aiEngine == SpliceKitAIEngineGemma4) {
        [self executeNaturalLanguageGemma:query completion:^(NSString *summary, NSString *error) {
            self.aiLoading = NO;

            if (error) {
                self.aiError = error;
                self.aiResults = nil;
                SpliceKit_log(@"[Gemma] Palette completion: error=%@", error);
            } else {
                // Wrap summary as a single display-only result
                self.aiResults = @[@{@"type": @"gemma_summary", @"summary": summary ?: @"Done."}];
                self.aiError = nil;
                self.aiCompletedQuery = query;
                SpliceKit_log(@"[Gemma] Palette completion: summary=%@",
                              summary.length > 200 ? [summary substringToIndex:200] : summary);
            }
            [self.tableView reloadData];
            [self updateStatusLabel];
            [self updateHeroStageAnimated:YES];
            if (self.aiResults.count > 0) {
                [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
                            byExtendingSelection:NO];
            }
        }];
        return;
    }

    // Dispatch to Apple Intelligence+ (agentic with tools)
    if (self.aiEngine == SpliceKitAIEngineAppleAgentic) {
        [self executeNaturalLanguageAppleAgentic:query completion:^(NSString *summary, NSString *error) {
            self.aiLoading = NO;

            if (error) {
                self.aiError = error;
                self.aiResults = nil;
                SpliceKit_log(@"[AppleAI+] Palette completion: error=%@", error);
            } else {
                self.aiResults = @[@{@"type": @"gemma_summary", @"summary": summary ?: @"Done."}];
                self.aiError = nil;
                self.aiCompletedQuery = query;
                SpliceKit_log(@"[AppleAI+] Palette completion: summary=%@",
                              summary.length > 200 ? [summary substringToIndex:200] : summary);
            }
            [self.tableView reloadData];
            [self updateStatusLabel];
            [self updateHeroStageAnimated:YES];
            if (self.aiResults.count > 0) {
                [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
                            byExtendingSelection:NO];
            }
        }];
        return;
    }

    // Detect question-type queries that Apple Intelligence can't answer
    // (it can only return actions, not information)
    NSString *lowerQuery = [query lowercaseString];
    BOOL isQuestion = [lowerQuery hasSuffix:@"?"] ||
        [lowerQuery hasPrefix:@"how "] || [lowerQuery hasPrefix:@"what "] ||
        [lowerQuery hasPrefix:@"which "] || [lowerQuery hasPrefix:@"where "] ||
        [lowerQuery hasPrefix:@"when "] || [lowerQuery hasPrefix:@"why "] ||
        [lowerQuery hasPrefix:@"who "] || [lowerQuery hasPrefix:@"tell me"] ||
        [lowerQuery hasPrefix:@"show me"] || [lowerQuery hasPrefix:@"list "] ||
        [lowerQuery hasPrefix:@"describe "];
    if (isQuestion) {
        self.aiLoading = NO;
        self.aiError = @"Apple Intelligence can only execute actions, not answer questions. Switch to Gemma 4 for questions.";
        [self.tableView reloadData];
        [self updateStatusLabel];
        [self updateHeroStageAnimated:YES];
        SpliceKit_log(@"[AppleAI] Question detected — Apple Intelligence cannot answer questions, suggesting Gemma 4");
        return;
    }

    [self executeNaturalLanguage:query completion:^(NSArray<NSDictionary *> *actions, NSString *error) {
        self.aiLoading = NO;

        if (error) {
            self.aiError = error;
            self.aiResults = nil;
        } else {
            // Check if the AI result is a single effect or transition request —
            // if so, search installed effects/transitions and show all matches
            if (actions.count == 1) {
                NSDictionary *act = actions[0];
                NSString *actType = act[@"type"];
                NSString *actName = act[@"name"];
                if (actName && ([actType isEqualToString:@"effect"] || [actType isEqualToString:@"transition"])) {
                    self.aiCompletedQuery = query;
                    self.aiLoading = NO;
                    NSString *filterType = [actType isEqualToString:@"transition"] ? @"transition" : @"filter";
                    // Extract keyword from user query for broader search
                    NSString *keyword = [self extractKeywordFromQuery:query];
                    [self showMatchingEffects:keyword ?: actName type:filterType];
                    return;
                }
            }
            self.aiResults = actions;
            self.aiError = nil;
            self.aiCompletedQuery = query;
        }
        [self.tableView reloadData];
        [self updateStatusLabel];
        [self updateHeroStageAnimated:YES];
        if (self.aiResults.count > 0) {
            [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
                        byExtendingSelection:NO];
        }
    }];
}

- (NSDictionary *)getTimelineContext {
    // Fetch timeline state to give the LLM context about duration, fps, clip count
    extern NSDictionary *SpliceKit_handleTimelineGetDetailedState(NSDictionary *params);
    __block NSDictionary *state = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            state = SpliceKit_handleTimelineGetDetailedState(@{@"limit": @(5)});
        } @catch (NSException *e) {
            SpliceKit_log(@"Failed to get timeline context: %@", e.reason);
        }
    });
    if (!state || state[@"error"]) return nil;

    NSMutableDictionary *ctx = [NSMutableDictionary dictionary];
    NSDictionary *dur = state[@"duration"];
    NSDictionary *playhead = state[@"playheadTime"];
    if (dur[@"seconds"] && [dur[@"seconds"] doubleValue] > 0) {
        ctx[@"durationSeconds"] = dur[@"seconds"];
    }
    if (playhead[@"seconds"]) ctx[@"playheadSeconds"] = playhead[@"seconds"];
    if (state[@"itemCount"]) ctx[@"clipCount"] = state[@"itemCount"];
    if (state[@"sequenceName"]) ctx[@"sequenceName"] = state[@"sequenceName"];

    // If duration is missing or zero, compute from items
    if (!ctx[@"durationSeconds"] || [ctx[@"durationSeconds"] doubleValue] <= 0) {
        NSArray *items = state[@"items"];
        double maxEnd = 0;
        for (NSDictionary *item in items) {
            NSDictionary *endTime = item[@"endTime"];
            double end = [endTime[@"seconds"] doubleValue];
            if (end > maxEnd) maxEnd = end;
        }
        if (maxEnd > 0) {
            ctx[@"durationSeconds"] = @(maxEnd);
        }
    }

    // Use frameRate directly if available, otherwise derive from frameDuration
    if (state[@"frameRate"]) {
        ctx[@"fps"] = state[@"frameRate"];
    } else {
        NSDictionary *fd = state[@"frameDuration"];
        if (fd[@"seconds"] && [fd[@"seconds"] doubleValue] > 0) {
            ctx[@"fps"] = @((int)round(1.0 / [fd[@"seconds"] doubleValue]));
        } else {
            ctx[@"fps"] = @(24);
        }
    }
    return ctx;
}

- (void)executeNaturalLanguage:(NSString *)query
                    completion:(void(^)(NSArray<NSDictionary *> *actions, NSString *error))completion {
    void (^fail)(NSString *) = ^(NSString *error) { completion(nil, error); };
    FCPPaletteRunAIWorker(^{
        NSDate *totalStart = [NSDate date];
        SpliceKit_log(@"[AppleAI] Starting query: \"%@\"", query);
        NSDictionary *timelineCtx = [self getTimelineContext];
        NSString *swiftScript = [self buildSwiftScript:query timelineContext:timelineCtx];

        NSString *scriptPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splicekit_ai.swift"];
        NSError *writeError = nil;
        if (![swiftScript writeToFile:scriptPath atomically:YES encoding:NSUTF8StringEncoding error:&writeError]) {
            SpliceKit_executeOnMainThreadAsync(^{
                fail(writeError.localizedDescription ?: @"Failed to write the AI script");
            });
            return;
        }

        NSDate *swiftStart = [NSDate date];
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/swift"];
        task.arguments = @[scriptPath];

        NSPipe *outputPipe = [NSPipe pipe];
        NSPipe *errorPipe = [NSPipe pipe];
        task.standardOutput = outputPipe;
        task.standardError = errorPipe;

        NSError *launchError = nil;
        if (![task launchAndReturnError:&launchError]) {
            SpliceKit_executeOnMainThreadAsync(^{
                fail(launchError.localizedDescription ?: @"Failed to launch AI");
            });
            return;
        }

        NSData *outputData = nil, *errorData = nil;
        NSString *readError = FCPPaletteReadTaskOutput(task, outputPipe, errorPipe, &outputData, &errorData);
        if (readError) {
            SpliceKit_executeOnMainThreadAsync(^{ fail(readError); });
            return;
        }

        BOOL scriptFailed = task.terminationStatus != 0;
        SpliceKit_log(@"[AppleAI] Swift exited: status=%d, elapsed=%.1fs, output=%lu bytes, stderr=%lu bytes",
                      task.terminationStatus, -[swiftStart timeIntervalSinceNow],
                      (unsigned long)outputData.length, (unsigned long)errorData.length);

        NSString *output = nil;
        id parsed = nil;
        if (scriptFailed) {
            NSString *diagnostic = errorData.length ? [[NSString alloc] initWithData:errorData encoding:NSUTF8StringEncoding] : nil;
            SpliceKit_log(@"[AppleAI] Script failed: %@", diagnostic);
        } else if (outputData.length) {
            output = [[NSString alloc] initWithData:outputData encoding:NSUTF8StringEncoding];
            output = [output stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (output.length) {
                NSRange start = [output rangeOfString:@"["];
                NSRange end = [output rangeOfString:@"]" options:NSBackwardsSearch];
                if (![output hasPrefix:@"{"] && start.location != NSNotFound &&
                    end.location != NSNotFound && end.location >= start.location) {
                    output = [output substringWithRange:NSMakeRange(start.location, end.location - start.location + 1)];
                }
                NSData *jsonData = [output dataUsingEncoding:NSUTF8StringEncoding];
                if (jsonData.length) parsed = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
            }
        }

        SpliceKit_executeOnMainThreadAsync(^{
            NSArray *actions = nil;
            NSString *error = nil;
            @try {
                if ([parsed isKindOfClass:[NSArray class]]) {
                    actions = [self postProcessActions:parsed query:query];
                } else {
                    actions = [self keywordFallback:query];
                    if (!actions.count) {
                        if (scriptFailed) {
                            error = @"Apple Intelligence not available. Try a more specific command name.";
                        } else if ([parsed isKindOfClass:[NSDictionary class]]) {
                            error = SpliceKit_jsonString(parsed[@"error"]);
                        }
                        if (!error) {
                            error = [NSString stringWithFormat:@"Could not parse AI response: %@",
                                output.length ? [output substringToIndex:MIN(output.length, 100)] : @"no UTF-8 response"];
                        }
                    }
                }
            } @catch (NSException *e) {
                error = e.reason ?: e.name;
            }
            SpliceKit_log(@"[AppleAI] Done: %.1fs | %lu action(s) | %@",
                          -[totalStart timeIntervalSinceNow], (unsigned long)actions.count, error ?: @"ok");
            completion(error ? nil : actions, error);
        });
    }, fail);
}

- (NSString *)buildSwiftScript:(NSString *)query timelineContext:(NSDictionary *)ctx {
    // Escape the query for embedding in Swift string
    NSString *escaped = [[query stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                          stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];

    // Build timeline context string for the prompt
    NSString *timelineInfo = @"No timeline info available.";
    if (ctx) {
        double duration = [ctx[@"durationSeconds"] doubleValue];
        double playhead = [ctx[@"playheadSeconds"] doubleValue];
        int fps = [ctx[@"fps"] intValue] ?: 24;
        int clips = [ctx[@"clipCount"] intValue];
        int totalFrames = (int)(duration * fps);
        timelineInfo = [NSString stringWithFormat:
            @"Current timeline: duration=%.2fs (%d frames), fps=%d, playhead=%.2fs, clips=%d",
            duration, totalFrames, fps, playhead, clips];
    }
    NSString *escapedCtx = [[timelineInfo stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                             stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];

    return [NSString stringWithFormat:@
        "import Foundation\n"
        "import FoundationModels\n"
        "\n"
        "let query = \"%@\"\n"
        "let timelineContext = \"%@\"\n"
        "\n"
        "let instructions = \"\"\"\n"
        "You are a Final Cut Pro command interpreter. Given a video editing instruction,\n"
        "return ONLY a JSON array of actions. No explanation, no markdown, just the JSON array.\n"
        "Output the MINIMUM actions needed. Never output more than 10 actions.\n"
        "\n"
        "ACTION TYPES:\n"
        "\n"
        "1. Timeline: {\"type\":\"timeline\",\"action\":\"NAME\"}\n"
        "   Edit: blade, bladeAll, delete, cut, copy, paste, undo, redo, joinClips, replaceWithGap, pasteAsConnected, insertGap\n"
        "   Select: selectAll, deselectAll, selectClipAtPlayhead\n"
        "   Trim: trimToPlayhead, trimStart, trimEnd, nudgeLeft, nudgeRight, nudgeUp, nudgeDown\n"
        "   Range: setRangeStart (mark in), setRangeEnd (mark out), clearRange\n"
        "   Markers: addMarker, addTodoMarker, addChapterMarker, deleteMarker, deleteMarkersInSelection, nextMarker, previousMarker\n"
        "   Nav: nextEdit, previousEdit, addTransition\n"
        "   Color: addColorBoard, addColorWheels, addColorCurves, addHueSaturation, addEnhanceLightAndColor, balanceColor, matchColor, addMagneticMask, resetColorBoard\n"
        "   Audio: adjustVolumeUp, adjustVolumeDown, detachAudio, volumeMute, addChannelEQ, enhanceAudio, matchAudio, addAudioFadeIn, addAudioFadeOut\n"
        "   Title: addBasicTitle, addBasicLowerThird\n"
        "   Speed: retimeNormal, retimeFast2x/4x/8x/20x, retimeSlow50/25/10, retimeReverse, retimeHold, freezeFrame, retimeBladeSpeed, retimeSpeedRampToZero, retimeSpeedRampFromZero\n"
        "   Clips: solo, disable, createCompoundClip, breakApartClipItems, addAdjustmentClip, liftFromPrimaryStoryline, createStoryline, renameClip, openInTimeline, backToParent\n"
        "   FX: removeEffects, pasteEffects, pasteAttributes, autoReframe, showTransformControls, showCropControls\n"
        "   Caption: addCaption, splitCaption, resolveOverlaps, importCaptions\n"
        "   Multicam: createMulticamClip, switchAngle01/02/03/04, cutAndSwitchAngle01/02\n"
        "   Rate: favorite, reject, unrate\n"
        "   View: zoomToFit, zoomIn, zoomOut, toggleSnapping, toggleSkimming, toggleInspector, toggleTimelineIndex, showAudioLanes, enterFullScreen, increaseClipHeight, decreaseClipHeight\n"
        "   Project: duplicateProject, snapshotProject, projectProperties, deleteGeneratedFiles, deleteRenderFiles, newProject, newEvent, importMedia, find, findAndReplaceTitle, revealInFinder, renderAll, exportXML, analyzeAndFix, recordVoiceover, backgroundTasks\n"
        "   App: showPreferences (preferences/settings)\n"
        "\n"
        "2. Playback: {\"type\":\"playback\",\"action\":\"NAME\"}\n"
        "   playPause, goToStart, goToEnd, nextFrame, prevFrame, nextFrame10, prevFrame10\n"
        "\n"
        "3. Seek: {\"type\":\"seek\",\"seconds\":N} — jump to exact timestamp\n"
        "\n"
        "4. Effect: {\"type\":\"effect\",\"name\":\"NAME\"} — apply a video effect\n"
        "   Gaussian Blur, Sharpen, Green Screen Keyer, Luma Keyer, Vignette, Noise Reduction,\n"
        "   Letterbox, Flipped, Black & White, Sepia, Aged Film, Film Grain,\n"
        "   Bloom, Glow, Pixellate, Posterize, Invert, Tilt-Shift, Drop Shadow,\n"
        "   Lens Flare, Stabilization, Rolling Shutter, Underwater\n"
        "\n"
        "5. Transition: {\"type\":\"transition\",\"name\":\"NAME\"} — apply a transition\n"
        "   Cross Dissolve, Flow, Fade To Color, Wipe, Push, Slide, Spin, Page Curl, Star, Zoom\n"
        "\n"
        "6. Menu: {\"type\":\"menu\",\"path\":[\"TopMenu\",\"SubMenu\",\"Item\"]} — execute any menu command\n"
        "   Use for app-level commands not in the lists above.\n"
        "   Example: open preferences = {\"type\":\"timeline\",\"action\":\"showPreferences\"}\n"
        "   Example: new project = {\"type\":\"menu\",\"path\":[\"File\",\"New\",\"Project...\"]}\n"
        "\n"
        "CRITICAL RULES:\n"
        "- Effects MUST use {\\\"type\\\":\\\"effect\\\",\\\"name\\\":\\\"...\\\"}. NEVER put effect names in timeline actions.\n"
        "- Transitions MUST use {\\\"type\\\":\\\"transition\\\",\\\"name\\\":\\\"...\\\"}. NEVER put transition names in timeline actions.\n"
        "- ONLY use action names from the lists above. NEVER invent names like addGaussianBlur, addVignette, addPosterize, adjustHueSaturation, hold.\n"
        "- goToStart = go to beginning. goToEnd = go to end. NEVER use seek for start/end.\n"
        "- nextFrame/prevFrame = advance/go back one frame. nextFrame10/prevFrame10 = 10 frames.\n"
        "- Use seek ONLY for specific timestamps (e.g. \\\"go to 5 seconds\\\").\n"
        "- \\\"cut here\\\" or \\\"blade\\\" with no time = just blade, no seek needed.\n"
        "- Each action does ONE thing. Do not add extra unrelated actions.\n"
        "- Speed actions need selectClipAtPlayhead first: 50%%=retimeSlow50, 25%%=retimeSlow25, 10%%=retimeSlow10, 2x=retimeFast2x, 4x=retimeFast4x, 8x=retimeFast8x, 20x=retimeFast20x.\n"
        "- \\\"stabilize\\\" or \\\"reduce camera shake\\\" = effect Stabilization. \\\"rolling shutter\\\" = effect Rolling Shutter.\n"
        "\n"
        "EXAMPLES:\n"
        "- \\\"blur\\\" -> [{\\\"type\\\":\\\"effect\\\",\\\"name\\\":\\\"Gaussian Blur\\\"}]\n"
        "- \\\"black and white\\\" -> [{\\\"type\\\":\\\"effect\\\",\\\"name\\\":\\\"Black & White\\\"}]\n"
        "- \\\"stabilize\\\" -> [{\\\"type\\\":\\\"effect\\\",\\\"name\\\":\\\"Stabilization\\\"}]\n"
        "- \\\"cross dissolve\\\" -> [{\\\"type\\\":\\\"transition\\\",\\\"name\\\":\\\"Cross Dissolve\\\"}]\n"
        "- \\\"cut at 3s\\\" -> [{\\\"type\\\":\\\"seek\\\",\\\"seconds\\\":3},{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"blade\\\"}]\n"
        "- \\\"blade here\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"blade\\\"}]\n"
        "- \\\"slow to half\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"selectClipAtPlayhead\\\"},{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"retimeSlow50\\\"}]\n"
        "- \\\"go to start\\\" -> [{\\\"type\\\":\\\"playback\\\",\\\"action\\\":\\\"goToStart\\\"}]\n"
        "- \\\"next frame\\\" -> [{\\\"type\\\":\\\"playback\\\",\\\"action\\\":\\\"nextFrame\\\"}]\n"
        "- \\\"undo\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"undo\\\"}]\n"
        "- \\\"remove first 2s\\\" -> [{\\\"type\\\":\\\"seek\\\",\\\"seconds\\\":2},{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"blade\\\"},{\\\"type\\\":\\\"seek\\\",\\\"seconds\\\":0},{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"selectClipAtPlayhead\\\"},{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"delete\\\"}]\n"
        "- \\\"open preferences\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"showPreferences\\\"}]\n"
        "- \\\"new project\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"newProject\\\"}]\n"
        "- \\\"mark in\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"setRangeStart\\\"}]\n"
        "- \\\"mute\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"selectClipAtPlayhead\\\"},{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"volumeMute\\\"}]\n"
        "- \\\"detach audio\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"selectClipAtPlayhead\\\"},{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"detachAudio\\\"}]\n"
        "- \\\"switch camera 2\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"switchAngle02\\\"}]\n"
        "- \\\"favorite\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"favorite\\\"}]\n"
        "- \\\"duplicate project\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"duplicateProject\\\"}]\n"
        "- \\\"show inspector\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"toggleInspector\\\"}]\n"
        "- \\\"crop\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"selectClipAtPlayhead\\\"},{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"showCropControls\\\"}]\n"
        "- \\\"nest clips\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"createCompoundClip\\\"}]\n"
        "- \\\"full screen\\\" -> [{\\\"type\\\":\\\"timeline\\\",\\\"action\\\":\\\"enterFullScreen\\\"}]\n"
        "\"\"\"\n"
        "\n"
        "let fullQuery = \"\\(timelineContext)\\n\\nUser request: \\(query)\"\n"
        "\n"
        "Task {\n"
        "    guard SystemLanguageModel.default.availability == .available else {\n"
        "        print(\"{\\\"error\\\": \\\"Apple Intelligence not available\\\"}\")\n"
        "        exit(1)\n"
        "    }\n"
        "    do {\n"
        "        let session = LanguageModelSession(instructions: instructions)\n"
        "        let response = try await session.respond(to: fullQuery)\n"
        "        print(response.content)\n"
        "    } catch LanguageModelSession.GenerationError.exceededContextWindowSize {\n"
        "        print(\"{\\\"error\\\": \\\"Exceeded model context window size\\\"}\")\n"
        "    } catch LanguageModelSession.GenerationError.guardrailViolation(_) {\n"
        "        print(\"{\\\"error\\\": \\\"Detected content likely to be unsafe\\\"}\")\n"
        "    } catch {\n"
        "        print(\"{\\\"error\\\": \\\"\\(error.localizedDescription)\\\"}\")\n"
        "    }\n"
        "    exit(0)\n"
        "}\n"
        "\n"
        "dispatchMain()\n",
        escaped, escapedCtx];
}

@end

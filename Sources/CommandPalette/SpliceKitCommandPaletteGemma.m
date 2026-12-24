//
//  SpliceKitCommandPaletteGemma.m
//  Runs the Gemma agent loop and reports its status in the command palette.
//

#import "SpliceKitCommandPaletteInternal.h"

@implementation SpliceKitCommandPalette (Gemma)

- (void)updateGemmaStatus:(NSString *)status {
    SpliceKit_executeOnMainThreadAsync(^{
        self.gemmaCurrentTask = status;
        if (self.aiLoading && self.aiEngine == SpliceKitAIEngineGemma4) {
            self.statusLabel.stringValue = status;
            // Also refresh the AI loading row in the table view
            if (self.tableView.numberOfRows > 0) {
                [self.tableView reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:0]
                                         columnIndexes:[NSIndexSet indexSetWithIndex:0]];
            }
        }
    });
}

static NSString * const kGemmaSystemPrompt =
    @"You are a Final Cut Pro editing assistant with direct programmatic control via tools.\n"
    @"Execute edits by calling tools. Never describe steps — just do them.\n\n"
    @"Rules:\n"
    @"1. Call get_timeline_clips first if you need to know what's on the timeline\n"
    @"2. Use seek_to_time(seconds) for playhead positioning — it's instant\n"
    @"3. Most edits require selecting a clip first: timeline_action(\"selectClipAtPlayhead\")\n"
    @"4. For connected clips (titles, B-roll), use select_clip_in_lane(lane=1 above, -1 below)\n"
    @"5. If a tool returns an error, try an alternative approach\n"
    @"6. When done, respond with a brief summary of what you changed\n\n"
    @"CRITICAL — batch operations:\n"
    @"For repetitive tasks (cutting at intervals, adding many markers, etc.), ALWAYS use batch tools:\n"
    @"- blade_at_times([3.0, 6.0, 9.0, ...]) — cut at many times in ONE call\n"
    @"- add_markers_at_times([...]) — add many markers in ONE call\n"
    @"- batch_timeline_actions([...]) — chain many actions in ONE call\n"
    @"Compute all needed times/actions upfront, then execute in a single tool call.\n"
    @"NEVER loop step-by-step (seek+blade, seek+blade...) — use the batch tool instead.\n\n"
    @"CAPABILITIES:\n"
    @"- Color: addColorBoard/Wheels/Curves, addHueSaturation, balanceColor, matchColor, addMagneticMask\n"
    @"- Speed: retimeSlow50/25/10, retimeFast2x/4x/8x/20x, retimeReverse, freezeFrame, retimeHold, retimeBladeSpeed, retimeSpeedRampToZero/FromZero\n"
    @"- Audio: adjustVolumeUp/Down, volumeMute, addAudioFadeIn/Out, detachAudio, addChannelEQ, enhanceAudio, matchAudio\n"
    @"- Captions: addCaption, splitCaption, resolveOverlaps, generate_captions (social media style)\n"
    @"- Multicam: createMulticamClip, switchAngle01-04, cutAndSwitchAngle01-02\n"
    @"- Compound clips: createCompoundClip, breakApartClipItems, openClip (enter), backToParent (exit)\n"
    @"- Storylines: createStoryline, liftFromPrimaryStoryline, overwriteToPrimaryStoryline\n"
    @"- Transitions: apply_transition (Cross Dissolve, Flow, Wipe, etc.) with freeze_extend option\n"
    @"- Effects: apply_effect (Gaussian Blur, Green Screen Keyer, Vignette, etc.), removeEffects, pasteEffects/Attributes\n"
    @"- Inspector: get/set_inspector_property (opacity, volume, positionX/Y, rotation, scaleX/Y)\n"
    @"- Transcript: open_transcript, get_transcript, delete_transcript_silences (remove pauses)\n"
    @"- Scene detection: detect_scene_changes (add markers or blade at cuts)\n"
    @"- FCPXML: generate_fcpxml, import_fcpxml, export_xml\n"
    @"- View: toggle_panel, capture_viewer/timeline for screenshots\n"
    @"- Trim: trimToPlayhead, trimStart, trimEnd, nudgeLeft/Right/Up/Down\n"
    @"- Auditions: createAudition, finalizeAudition, nextAuditionPick, previousAuditionPick\n"
    @"- Rating: favorite, reject, unrate\n"
    @"- Project: newProject, newEvent, duplicateProject, importMedia, analyzeAndFix, share_project";

- (void)executeNaturalLanguageGemma:(NSString *)query
                         completion:(void(^)(NSString *summary, NSString *error))completion {

    // Check for repeat pattern first (faster than multi-turn LLM loop)
    if ([self handleRepeatPatternIfNeeded:query completion:completion]) return;

    FCPPaletteRunAIWorker(^{
        self.gemmaCancelled = NO;
        NSDate *totalStart = [NSDate date];
        SpliceKit_log(@"[Gemma] ═══ Starting query: \"%@\" ═══", query);

        // 1. Check MLX server availability — auto-start if not running
        [self updateGemmaStatus:@"Connecting to MLX server..."];
        NSDate *phaseStart = [NSDate date];
        if (![self isMLXServerAvailable]) {
            SpliceKit_log(@"[Gemma] MLX server not available, attempting auto-start...");
            NSString *startErr = [self autoStartMLXServer];
            if (startErr) {
                SpliceKit_log(@"[Gemma] Auto-start failed (%.1fs): %@", -[phaseStart timeIntervalSinceNow], startErr);
                SpliceKit_executeOnMainThreadAsync(^{ completion(nil, startErr); });
                return;
            }
        }
        SpliceKit_log(@"[Gemma] MLX server available (%.1fs)", -[phaseStart timeIntervalSinceNow]);

        // 2. Get timeline context
        [self updateGemmaStatus:@"Reading timeline..."];
        phaseStart = [NSDate date];
        NSDictionary *ctx = [self getTimelineContext];
        SpliceKit_log(@"[Gemma] Timeline context: %.1fs | clips=%@ duration=%@s project=%@",
                      -[phaseStart timeIntervalSinceNow],
                      ctx[@"clipCount"] ?: @"?",
                      ctx[@"durationSeconds"] ?: @"?",
                      ctx[@"sequenceName"] ?: @"none");

        // 3. Build system prompt with context
        NSMutableString *systemMsg = [kGemmaSystemPrompt mutableCopy];
        if (ctx) {
            [systemMsg appendFormat:@"\n\nCurrent state:\n- Timeline: %.1fs, %@ fps, %@ clips\n- Playhead: %.1fs\n- Project: %@",
                [ctx[@"durationSeconds"] doubleValue],
                ctx[@"fps"] ?: @"24",
                ctx[@"clipCount"] ?: @"?",
                [ctx[@"playheadSeconds"] doubleValue],
                ctx[@"sequenceName"] ?: @"(unknown)"];
        }

        // 4. Init conversation
        NSMutableArray *messages = [NSMutableArray arrayWithArray:@[
            @{@"role": @"system", @"content": systemMsg},
            @{@"role": @"user", @"content": query}
        ]];
        NSInteger iterationCount = 0;

        // 5. Build tool schema
        NSArray *tools = [self buildGemmaToolSchema];
        SpliceKit_log(@"[Gemma] Tool schema: %lu tools", (unsigned long)tools.count);

        // 6. Agent loop
        NSString *finalSummary = nil;
        NSString *finalError = nil;
        NSInteger totalToolCalls = 0;
        NSTimeInterval totalLLMTime = 0;
        NSTimeInterval totalToolTime = 0;

        while (iterationCount < self.gemmaMaxIterations && !self.gemmaCancelled) {
            iterationCount++;
            [self updateGemmaStatus:[NSString stringWithFormat:@"Thinking... (step %ld) — Esc to stop", (long)iterationCount]];

            SpliceKit_log(@"[Gemma] ─── Step %ld: calling LLM (%lu messages) ───",
                          (long)iterationCount, (unsigned long)messages.count);
            NSDate *llmStart = [NSDate date];
            NSDictionary *response = [self gemmaCallMLX:messages tools:tools];
            NSTimeInterval llmElapsed = -[llmStart timeIntervalSinceNow];
            totalLLMTime += llmElapsed;

            id error = response[@"error"];
            if (error && error != NSNull.null) {
                finalError = SpliceKit_jsonString(error) ?:
                    ([error isKindOfClass:[NSDictionary class]] ? SpliceKit_jsonString(error[@"message"]) : nil) ?:
                    @"The model returned an error";
                SpliceKit_log(@"[Gemma] Step %ld: LLM error after %.1fs: %@",
                              (long)iterationCount, llmElapsed, finalError);
                break;
            }

            NSArray *choices = response[@"choices"];
            if (![choices isKindOfClass:[NSArray class]] || choices.count == 0) {
                finalError = @"Missing or invalid choices in model response";
                break;
            }
            NSDictionary *choice = choices.firstObject;
            NSDictionary *message = [choice isKindOfClass:[NSDictionary class]] ? choice[@"message"] : nil;
            if (![message isKindOfClass:[NSDictionary class]]) {
                finalError = @"Missing or invalid message in model response";
                break;
            }

            NSString *finishReason = SpliceKit_jsonString(choice[@"finish_reason"]) ?: @"?";
            id rawCalls = message[@"tool_calls"];
            NSArray *toolCalls = nil;
            if (rawCalls && rawCalls != NSNull.null) {
                if (![rawCalls isKindOfClass:[NSArray class]]) {
                    finalError = @"Invalid tool_calls in model response";
                    break;
                }
                toolCalls = rawCalls;
            }

            if (!toolCalls.count) {
                id content = message[@"content"];
                finalSummary = SpliceKit_jsonString(content);
                if (!content || content == NSNull.null) finalSummary = @"Done.";
                if (!finalSummary) finalError = @"Invalid content in model response";
                SpliceKit_log(@"[Gemma] Step %ld: text response (finish=%@): %@",
                              (long)iterationCount, finishReason,
                              finalSummary.length > 200 ? [finalSummary substringToIndex:200] : finalSummary);
                break;
            }

            SpliceKit_log(@"[Gemma] Step %ld: %lu tool call(s) (finish=%@, LLM=%.1fs)",
                          (long)iterationCount, (unsigned long)toolCalls.count, finishReason, llmElapsed);

            [messages addObject:message];

            // Execute each tool call
            for (NSDictionary *toolCall in toolCalls) {
                if (self.gemmaCancelled) break;

                NSDictionary *function = [toolCall isKindOfClass:[NSDictionary class]] ? toolCall[@"function"] : nil;
                NSString *toolName = [function isKindOfClass:[NSDictionary class]] ? SpliceKit_jsonString(function[@"name"]) : nil;
                if (!toolName.length) {
                    finalError = @"Invalid tool call in model response";
                    break;
                }
                NSString *toolCallId = SpliceKit_jsonString(toolCall[@"id"]);
                if (!toolCallId.length) toolCallId = NSUUID.UUID.UUIDString;

                id args = function[@"arguments"] ?: @{};
                if (args == NSNull.null || [args isEqual:@""]) args = @{};
                if ([args isKindOfClass:[NSString class]]) {
                    NSData *data = [args dataUsingEncoding:NSUTF8StringEncoding];
                    args = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
                }

                [self updateGemmaStatus:[NSString stringWithFormat:@"Calling %@...", toolName]];
                totalToolCalls++;

                NSDate *toolStart = [NSDate date];
                NSDictionary *toolResult = [args isKindOfClass:[NSDictionary class]]
                    ? [self gemmaExecuteTool:toolName arguments:args]
                    : @{@"error": @"Tool arguments must be a JSON object"};
                NSTimeInterval toolElapsed = -[toolStart timeIntervalSinceNow];
                totalToolTime += toolElapsed;

                BOOL toolHadError = toolResult[@"error"] != nil;
                SpliceKit_log(@"[Gemma]   tool[%ld] %@(%@) → %.3fs %@",
                              (long)totalToolCalls, toolName, args ?: @{}, toolElapsed,
                              toolHadError ? [NSString stringWithFormat:@"ERROR: %@", toolResult[@"error"]] : @"ok");

                NSData *resultData = [NSJSONSerialization isValidJSONObject:toolResult]
                    ? [NSJSONSerialization dataWithJSONObject:toolResult options:0 error:nil] : nil;
                NSString *resultStr = resultData ? [[NSString alloc] initWithData:resultData encoding:NSUTF8StringEncoding] : nil;
                if (!resultStr) resultStr = @"{\"error\":\"Tool result could not be serialized as JSON\"}";

                // Truncate very large results to stay within context
                if (resultStr.length > 8000) {
                    SpliceKit_log(@"[Gemma]   tool result truncated: %lu -> 7900 chars", (unsigned long)resultStr.length);
                    resultStr = [[resultStr substringToIndex:7900] stringByAppendingString:@"...(truncated)"];
                }

                // Append tool result message
                [messages addObject:@{
                    @"role": @"tool",
                    @"tool_call_id": toolCallId,
                    @"content": resultStr
                }];
            }
            if (finalError) break;
        }

        if (self.gemmaCancelled) {
            finalError = @"Cancelled";
        } else if (!finalSummary && !finalError) {
            finalSummary = [NSString stringWithFormat:@"Completed %ld steps (max iterations reached)", (long)iterationCount];
        }

        NSTimeInterval totalElapsed = -[totalStart timeIntervalSinceNow];
        SpliceKit_log(@"[Gemma] ═══ Done: %.1fs total | %ld steps | %ld tool calls | LLM=%.1fs Tool=%.1fs | %@ ═══",
                      totalElapsed, (long)iterationCount, (long)totalToolCalls,
                      totalLLMTime, totalToolTime,
                      finalError ? [NSString stringWithFormat:@"ERROR: %@", finalError] : @"OK");

        SpliceKit_executeOnMainThreadAsync(^{ completion(finalSummary, finalError); });
    }, ^(NSString *error) { completion(nil, error); });
}

@end

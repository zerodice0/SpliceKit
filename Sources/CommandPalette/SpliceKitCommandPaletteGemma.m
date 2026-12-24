//
//  SpliceKitCommandPaletteGemma.m
//  Runs the Gemma agent loop and reports its status in the command palette.
//

#import "SpliceKitCommandPaletteInternal.h"

@implementation SpliceKitCommandPalette (Gemma)

- (void)updateGemmaStatus:(NSString *)status {
    self.gemmaCurrentTask = status;
    dispatch_async(dispatch_get_main_queue(), ^{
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

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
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
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(nil, startErr);
                });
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
        self.gemmaMessages = [NSMutableArray arrayWithArray:@[
            @{@"role": @"system", @"content": systemMsg},
            @{@"role": @"user", @"content": query}
        ]];
        self.gemmaIterationCount = 0;
        self.gemmaCancelled = NO;

        // 5. Build tool schema
        NSArray *tools = [self buildGemmaToolSchema];
        SpliceKit_log(@"[Gemma] Tool schema: %lu tools", (unsigned long)tools.count);

        // 6. Agent loop
        NSString *finalSummary = nil;
        NSString *finalError = nil;
        NSInteger totalToolCalls = 0;
        NSTimeInterval totalLLMTime = 0;
        NSTimeInterval totalToolTime = 0;

        while (self.gemmaIterationCount < self.gemmaMaxIterations && !self.gemmaCancelled) {
            self.gemmaIterationCount++;
            [self updateGemmaStatus:[NSString stringWithFormat:@"Thinking... (step %ld) — Esc to stop", (long)self.gemmaIterationCount]];

            SpliceKit_log(@"[Gemma] ─── Step %ld: calling LLM (%lu messages) ───",
                          (long)self.gemmaIterationCount, (unsigned long)self.gemmaMessages.count);
            NSDate *llmStart = [NSDate date];
            NSDictionary *response = [self gemmaCallMLX:self.gemmaMessages tools:tools];
            NSTimeInterval llmElapsed = -[llmStart timeIntervalSinceNow];
            totalLLMTime += llmElapsed;

            if (response[@"error"]) {
                SpliceKit_log(@"[Gemma] Step %ld: LLM error after %.1fs: %@",
                              (long)self.gemmaIterationCount, llmElapsed, response[@"error"]);
                finalError = response[@"error"];
                break;
            }

            // Extract choices[0].message
            NSArray *choices = response[@"choices"];
            if (!choices || choices.count == 0) {
                finalError = @"Empty response from model";
                SpliceKit_log(@"[Gemma] Step %ld: empty choices array", (long)self.gemmaIterationCount);
                break;
            }
            NSDictionary *message = choices[0][@"message"];
            if (!message) {
                finalError = @"No message in response";
                break;
            }

            NSString *finishReason = choices[0][@"finish_reason"] ?: @"?";
            NSArray *toolCalls = message[@"tool_calls"];

            // If no tool calls, the model is done — extract text response
            if (!toolCalls || toolCalls.count == 0) {
                finalSummary = message[@"content"] ?: @"Done.";
                SpliceKit_log(@"[Gemma] Step %ld: text response (finish=%@): %@",
                              (long)self.gemmaIterationCount, finishReason,
                              finalSummary.length > 200 ? [finalSummary substringToIndex:200] : finalSummary);
                break;
            }

            SpliceKit_log(@"[Gemma] Step %ld: %lu tool call(s) (finish=%@, LLM=%.1fs)",
                          (long)self.gemmaIterationCount, (unsigned long)toolCalls.count, finishReason, llmElapsed);

            // Append assistant message (with tool_calls) to conversation
            [self.gemmaMessages addObject:message];

            // Execute each tool call
            for (NSDictionary *toolCall in toolCalls) {
                if (self.gemmaCancelled) break;

                NSDictionary *function = toolCall[@"function"];
                NSString *toolName = function[@"name"];
                NSString *toolCallId = toolCall[@"id"] ?: [[NSUUID UUID] UUIDString];

                // Parse arguments (may be string or dict)
                NSDictionary *args = nil;
                id argsRaw = function[@"arguments"];
                if ([argsRaw isKindOfClass:[NSString class]]) {
                    NSData *argsData = [(NSString *)argsRaw dataUsingEncoding:NSUTF8StringEncoding];
                    if (argsData) {
                        args = [NSJSONSerialization JSONObjectWithData:argsData options:0 error:nil];
                    }
                } else if ([argsRaw isKindOfClass:[NSDictionary class]]) {
                    args = argsRaw;
                }

                [self updateGemmaStatus:[NSString stringWithFormat:@"Calling %@...", toolName]];
                totalToolCalls++;

                NSDate *toolStart = [NSDate date];
                NSDictionary *toolResult = [self gemmaExecuteTool:toolName arguments:args];
                NSTimeInterval toolElapsed = -[toolStart timeIntervalSinceNow];
                totalToolTime += toolElapsed;

                BOOL toolHadError = toolResult[@"error"] != nil;
                SpliceKit_log(@"[Gemma]   tool[%ld] %@(%@) → %.3fs %@",
                              (long)totalToolCalls, toolName, args ?: @{}, toolElapsed,
                              toolHadError ? [NSString stringWithFormat:@"ERROR: %@", toolResult[@"error"]] : @"ok");

                // Serialize result for the model
                NSString *resultStr = nil;
                NSData *resultData = [NSJSONSerialization dataWithJSONObject:toolResult options:0 error:nil];
                if (resultData) {
                    resultStr = [[NSString alloc] initWithData:resultData encoding:NSUTF8StringEncoding];
                } else {
                    resultStr = [toolResult description];
                }

                // Truncate very large results to stay within context
                if (resultStr.length > 8000) {
                    SpliceKit_log(@"[Gemma]   tool result truncated: %lu -> 7900 chars", (unsigned long)resultStr.length);
                    resultStr = [[resultStr substringToIndex:7900] stringByAppendingString:@"...(truncated)"];
                }

                // Append tool result message
                [self.gemmaMessages addObject:@{
                    @"role": @"tool",
                    @"tool_call_id": toolCallId,
                    @"content": resultStr
                }];
            }
        }

        if (self.gemmaCancelled) {
            finalError = @"Cancelled";
        } else if (!finalSummary && !finalError) {
            finalSummary = [NSString stringWithFormat:@"Completed %ld steps (max iterations reached)",
                           (long)self.gemmaIterationCount];
        }

        NSTimeInterval totalElapsed = -[totalStart timeIntervalSinceNow];
        SpliceKit_log(@"[Gemma] ═══ Done: %.1fs total | %ld steps | %ld tool calls | LLM=%.1fs Tool=%.1fs | %@ ═══",
                      totalElapsed, (long)self.gemmaIterationCount, (long)totalToolCalls,
                      totalLLMTime, totalToolTime,
                      finalError ? [NSString stringWithFormat:@"ERROR: %@", finalError] : @"OK");

        dispatch_async(dispatch_get_main_queue(), ^{
            completion(finalSummary, finalError);
        });
    });
}

@end

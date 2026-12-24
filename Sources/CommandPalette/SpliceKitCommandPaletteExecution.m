//
//  SpliceKitCommandPaletteExecution.m
//  Dispatches selected commands and AI action lists to Final Cut Pro and the bridge.
//

#import "SpliceKitCommandPaletteInternal.h"

// These are defined in Sources/Server — we call them directly to avoid
// going through the TCP socket when executing commands from within the process.
extern NSDictionary *SpliceKit_handleTimelineAction(NSDictionary *params);
extern NSDictionary *SpliceKit_handlePlayback(NSDictionary *params);

NSString *FCPPaletteEffectName(NSString *name) {
    if ([name isKindOfClass:[NSString class]] &&
        ([name caseInsensitiveCompare:@"Keyer"] == NSOrderedSame ||
         [name caseInsensitiveCompare:@"Chroma Keyer"] == NSOrderedSame)) {
        return @"Green Screen Keyer";
    }
    return name;
}

@implementation SpliceKitCommandPalette (Execution)

#pragma mark - Execute
- (void)executeSelectedCommand:(id)sender {
    NSInteger row = self.tableView.selectedRow;
    if (row < 0) return;

    // If AI result row is selected
    if ((self.aiLoading || self.aiResults.count > 0) && row == 0) {
        if (self.aiResults.count > 0) {
            [self hidePalette];
            [self executeAIResults:self.aiResults];
        }
        return;
    }

    SpliceKitCommand *cmd = [self commandForDisplayRow:row];
    if (!cmd || cmd.isSeparatorRow) return;

    // Don't hide palette for browse commands — they repopulate it
    if ([cmd.type isEqualToString:@"transition_browse"]) {
        [self enterTransitionBrowseMode];
        return;
    }
    if ([cmd.type isEqualToString:@"effect_browse"]) {
        [self enterEffectBrowseMode:@"filter"];
        return;
    }
    if ([cmd.type isEqualToString:@"generator_browse"]) {
        [self enterEffectBrowseMode:@"generator"];
        return;
    }
    if ([cmd.type isEqualToString:@"title_browse"]) {
        [self enterEffectBrowseMode:@"title"];
        return;
    }
    if ([cmd.type isEqualToString:@"favorites_browse"]) {
        [self enterFavoritesBrowseMode];
        return;
    }
    [self performAnimatedExecutionForCommand:cmd];
}

- (NSDictionary *)executeCommand:(NSString *)action type:(NSString *)type {
    __block NSDictionary *result = nil;

    if ([type isEqualToString:@"timeline"]) {
        result = SpliceKit_handleTimelineAction(@{@"action": action});
    } else if ([type isEqualToString:@"playback"]) {
        result = SpliceKit_handlePlayback(@{@"action": action});
    } else if ([type isEqualToString:@"transcript"]) {
        SpliceKit_executeOnMainThread(^{
            Class panelClass = objc_getClass("SpliceKitTranscriptPanel");
            if (!panelClass) return;
            id panel = ((id (*)(id, SEL))objc_msgSend)((id)panelClass, @selector(sharedPanel));
            if ([action isEqualToString:@"openTranscript"]) {
                ((void (*)(id, SEL))objc_msgSend)(panel, @selector(showPanel));
            } else if ([action isEqualToString:@"closeTranscript"]) {
                ((void (*)(id, SEL))objc_msgSend)(panel, @selector(hidePanel));
            }
        });
        result = @{@"action": action, @"status": @"ok"};
    } else if ([type isEqualToString:@"captions"]) {
        SpliceKit_executeOnMainThread(^{
            Class panelClass = objc_getClass("SpliceKitCaptionPanel");
            if (!panelClass) return;
            id panel = ((id (*)(id, SEL))objc_msgSend)((id)panelClass, @selector(sharedPanel));
            if ([action isEqualToString:@"openCaptions"]) {
                ((void (*)(id, SEL))objc_msgSend)(panel, @selector(showPanel));
            } else if ([action isEqualToString:@"closeCaptions"]) {
                ((void (*)(id, SEL))objc_msgSend)(panel, @selector(hidePanel));
            }
        });
        result = @{@"action": action, @"status": @"ok"};
    } else if ([type isEqualToString:@"mixer"]) {
        SpliceKit_executeOnMainThread(^{
            Class panelClass = objc_getClass("SpliceKitMixerPanel");
            if (!panelClass) return;
            id panel = ((id (*)(id, SEL))objc_msgSend)((id)panelClass, @selector(sharedPanel));
            if ([action isEqualToString:@"openMixer"]) {
                ((void (*)(id, SEL))objc_msgSend)(panel, @selector(showPanel));
            } else if ([action isEqualToString:@"closeMixer"]) {
                ((void (*)(id, SEL))objc_msgSend)(panel, @selector(hidePanel));
            }
        });
        result = @{@"action": action, @"status": @"ok"};
    } else if ([type isEqualToString:@"livecam"]) {
        SpliceKit_executeOnMainThread(^{
            Class panelClass = objc_getClass("SpliceKitLiveCamPanel");
            if (!panelClass) return;
            id panel = ((id (*)(id, SEL))objc_msgSend)((id)panelClass, @selector(sharedPanel));
            if ([action isEqualToString:@"openLiveCam"]) {
                ((void (*)(id, SEL))objc_msgSend)(panel, @selector(showPanel));
            } else if ([action isEqualToString:@"closeLiveCam"]) {
                ((void (*)(id, SEL))objc_msgSend)(panel, @selector(hidePanel));
            }
        });
        result = @{@"action": action, @"status": @"ok"};
    } else if ([type isEqualToString:@"transition_browse"]) {
        // Switch palette into transition browsing mode
        [self enterTransitionBrowseMode];
        result = @{@"action": action, @"status": @"ok"};
    } else if ([type isEqualToString:@"transition_apply"]) {
        extern NSDictionary *SpliceKit_handleTransitionsApply(NSDictionary *params);
        result = SpliceKit_handleTransitionsApply(@{@"effectID": action});
    } else if ([type isEqualToString:@"title_apply"] || [type isEqualToString:@"generator_apply"]) {
        extern NSDictionary *SpliceKit_handleTitleInsert(NSDictionary *params);
        result = SpliceKit_handleTitleInsert(@{@"effectID": action});
    } else if ([type isEqualToString:@"effect_apply"]) {
        extern NSDictionary *SpliceKit_handleEffectsApply(NSDictionary *params);
        result = SpliceKit_handleEffectsApply(@{@"effectID": action});
    } else if ([type isEqualToString:@"effect_apply_by_name"]) {
        extern NSDictionary *SpliceKit_handleEffectsApply(NSDictionary *params);
        result = SpliceKit_handleEffectsApply(@{@"name": action});
    } else if ([type isEqualToString:@"subject_stabilize"]) {
        // Run on background thread — tracking takes time
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            extern NSDictionary *SpliceKit_handleSubjectStabilize(NSDictionary *params);
            NSDictionary *r = SpliceKit_handleSubjectStabilize(@{});
            dispatch_async(dispatch_get_main_queue(), ^{
                if (r[@"error"]) {
                    SpliceKit_log(@"[Stabilize] Error: %@", r[@"error"]);
                } else {
                    SpliceKit_log(@"[Stabilize] Complete: %@ keyframes applied", r[@"keyframesApplied"]);
                }
            });
        });
        result = @{@"action": action, @"status": @"started"};
    } else if ([type isEqualToString:@"silence_options"]) {
        [self showSilenceOptionsPanel];
        result = @{@"action": action, @"status": @"started"};
    } else if ([type isEqualToString:@"scene_options"]) {
        [self showSceneDetectionOptionsPanel];
        result = @{@"action": action, @"status": @"started"};
    } else if ([type isEqualToString:@"spine_action"]) {
        // Spine manipulation actions (shuffle, reverse)
        if ([action isEqualToString:@"shuffle"]) {
            extern NSDictionary *SpliceKit_handleSpineGetItems(NSDictionary *params);
            extern NSDictionary *SpliceKit_handleSpineReorder(NSDictionary *params);

            NSDictionary *state = SpliceKit_handleSpineGetItems(@{});
            NSArray *items = state[@"items"];
            if (!items || [items count] < 2) {
                result = @{@"error": @"Need at least 2 clips to shuffle"};
            } else {
                // Collect clip indices (skip transitions)
                NSMutableArray *clipIndices = [NSMutableArray array];
                for (NSDictionary *item in items) {
                    NSString *cls = item[@"class"] ?: @"";
                    if (![cls containsString:@"Transition"]) {
                        [clipIndices addObject:@(clipIndices.count)];
                    }
                }
                // Fisher-Yates shuffle
                for (NSInteger i = clipIndices.count - 1; i > 0; i--) {
                    NSInteger j = arc4random_uniform((uint32_t)(i + 1));
                    [clipIndices exchangeObjectAtIndex:i withObjectAtIndex:j];
                }
                result = SpliceKit_handleSpineReorder(@{@"order": clipIndices});
                if (result[@"status"]) {
                    SpliceKit_log(@"[Shuffle] Reordered %@ clips (%@ transitions removed)",
                        result[@"clipsReordered"], result[@"transitionsRemoved"]);
                }
            }
        } else if ([action isEqualToString:@"reverse"]) {
            extern NSDictionary *SpliceKit_handleSpineGetItems(NSDictionary *params);
            extern NSDictionary *SpliceKit_handleSpineReorder(NSDictionary *params);

            NSDictionary *state = SpliceKit_handleSpineGetItems(@{});
            NSArray *items = state[@"items"];
            if (!items || [items count] < 2) {
                result = @{@"error": @"Need at least 2 clips to reverse"};
            } else {
                NSMutableArray *clipIndices = [NSMutableArray array];
                for (NSDictionary *item in items) {
                    NSString *cls = item[@"class"] ?: @"";
                    if (![cls containsString:@"Transition"]) {
                        [clipIndices addObject:@(clipIndices.count)];
                    }
                }
                // Reverse the array
                NSArray *reversed = [[clipIndices reverseObjectEnumerator] allObjects];
                result = SpliceKit_handleSpineReorder(@{@"order": reversed});
                if (result[@"status"]) {
                    SpliceKit_log(@"[Reverse] Reversed %@ clips", result[@"clipsReordered"]);
                }
            }
        } else {
            result = @{@"error": [NSString stringWithFormat:@"Unknown spine action: %@", action]};
        }
    } else if ([type isEqualToString:@"batch_export"]) {
        extern NSDictionary *SpliceKit_handleBatchExport(NSDictionary *params);
        result = SpliceKit_handleBatchExport(@{@"scope": @"all"});
    } else if ([type isEqualToString:@"bridge_options"]) {
        [self showBridgeOptionsPanel];
        result = @{@"action": action, @"status": @"ok"};
    } else if ([type isEqualToString:@"beats"]) {
        SpliceKit_log(@"[Beats] detect requires filePath. Use via MCP: detect_beats(file_path)");
        result = @{@"status": @"info", @"message": @"Use via MCP: detect_beats(file_path). Provide path to any MP3/WAV/M4A file."};
    } else if ([type isEqualToString:@"flexmusic"]) {
        // FlexMusic commands — dispatch to JSON-RPC handlers
        if ([action isEqualToString:@"listSongs"]) {
            extern NSDictionary *SpliceKit_handleFlexMusicListSongs(NSDictionary *params);
            result = SpliceKit_handleFlexMusicListSongs(@{});
            // Log summary for palette feedback
            NSArray *songs = result[@"songs"];
            if (songs) {
                SpliceKit_log(@"[FlexMusic] Found %lu songs", (unsigned long)songs.count);
            }
        } else if ([action isEqualToString:@"addToTimeline"]) {
            // Needs a song UID — show a message that this should be used via MCP
            SpliceKit_log(@"[FlexMusic] addToTimeline requires songUID parameter. Use via MCP: flexmusic_add_to_timeline(song_uid)");
            result = @{@"status": @"info", @"message": @"Use via MCP: flexmusic_add_to_timeline(song_uid). Run 'Browse FlexMusic Songs' first to find song UIDs."};
        } else if ([action isEqualToString:@"getTiming"]) {
            SpliceKit_log(@"[FlexMusic] getTiming requires songUID and durationSeconds. Use via MCP: flexmusic_get_timing(song_uid, duration_seconds)");
            result = @{@"status": @"info", @"message": @"Use via MCP: flexmusic_get_timing(song_uid, duration_seconds)"};
        } else if ([action isEqualToString:@"renderToFile"]) {
            SpliceKit_log(@"[FlexMusic] renderToFile requires songUID, durationSeconds, outputPath. Use via MCP: flexmusic_render_to_file(...)");
            result = @{@"status": @"info", @"message": @"Use via MCP: flexmusic_render_to_file(song_uid, duration_seconds, output_path)"};
        } else {
            result = @{@"error": [NSString stringWithFormat:@"Unknown flexmusic action: %@", action]};
        }
    } else if ([type isEqualToString:@"montage"]) {
        // Montage commands — dispatch to JSON-RPC handlers
        if ([action isEqualToString:@"auto"]) {
            SpliceKit_log(@"[Montage] auto requires songUID. Use via MCP: montage_auto(song_uid, event_name, style)");
            result = @{@"status": @"info", @"message": @"Use via MCP: montage_auto(song_uid, event_name, style, project_name). Run 'Browse FlexMusic Songs' first."};
        } else if ([action isEqualToString:@"analyzeClips"]) {
            extern NSDictionary *SpliceKit_handleMontageAnalyze(NSDictionary *params);
            result = SpliceKit_handleMontageAnalyze(@{});
            NSArray *clips = result[@"clips"];
            if (clips) {
                SpliceKit_log(@"[Montage] Analyzed %lu clips", (unsigned long)clips.count);
            }
        } else if ([action isEqualToString:@"planEdit"]) {
            SpliceKit_log(@"[Montage] planEdit requires beats, clips, style. Use via MCP: montage_plan_edit(...)");
            result = @{@"status": @"info", @"message": @"Use via MCP: montage_plan_edit(beats, clips, style)"};
        } else if ([action isEqualToString:@"assemble"]) {
            SpliceKit_log(@"[Montage] assemble requires editPlan. Use via MCP: montage_assemble(edit_plan, project_name, song_file)");
            result = @{@"status": @"info", @"message": @"Use via MCP: montage_assemble(edit_plan, project_name, song_file)"};
        } else {
            result = @{@"error": [NSString stringWithFormat:@"Unknown montage action: %@", action]};
        }
    } else if ([type isEqualToString:@"bridge_toggle"]) {
        if ([action isEqualToString:@"toggleEffectDragAsAdjustmentClip"]) {
            BOOL newState = !SpliceKit_isEffectDragAsAdjustmentClipEnabled();
            SpliceKit_setEffectDragAsAdjustmentClipEnabled(newState);
            result = @{@"action": action, @"status": @"ok",
                       @"effectDragAsAdjustmentClip": @(newState)};
        } else if ([action isEqualToString:@"toggleViewerPinchZoom"]) {
            BOOL newState = !SpliceKit_isViewerPinchZoomEnabled();
            SpliceKit_setViewerPinchZoomEnabled(newState);
            result = @{@"action": action, @"status": @"ok",
                       @"viewerPinchZoom": @(newState)};
        } else {
            result = @{@"error": [NSString stringWithFormat:@"Unknown toggle: %@", action]};
        }
    } else if ([type isEqualToString:@"bridge_conform_cycle"]) {
        NSString *current = SpliceKit_getDefaultSpatialConformType();
        NSString *next;
        if ([current isEqualToString:@"fit"]) next = @"fill";
        else if ([current isEqualToString:@"fill"]) next = @"none";
        else next = @"fit";
        SpliceKit_setDefaultSpatialConformType(next);
        result = @{@"action": action, @"status": @"ok",
                   @"defaultSpatialConformType": next};
    } else if ([type isEqualToString:@"dual_timeline"]) {
        if ([action isEqualToString:@"open"]) {
            result = SpliceKit_dualTimelineOpen(@{});
        } else if ([action isEqualToString:@"syncRoot"]) {
            result = SpliceKit_dualTimelineSyncRoot(@{});
        } else if ([action isEqualToString:@"openSelectedInSecondary"]) {
            result = SpliceKit_dualTimelineOpenSelectedInSecondary(@{});
        } else if ([action isEqualToString:@"focusPrimary"]) {
            result = SpliceKit_dualTimelineFocus(@{@"pane": @"primary"});
        } else if ([action isEqualToString:@"focusSecondary"]) {
            result = SpliceKit_dualTimelineFocus(@{@"pane": @"secondary"});
        } else if ([action isEqualToString:@"close"]) {
            result = SpliceKit_dualTimelineClose(@{});
        } else if ([action isEqualToString:@"toggleSecondaryBrowser"]) {
            result = SpliceKit_dualTimelineTogglePanel(@{@"pane": @"secondary", @"panel": @"browser"});
        } else if ([action isEqualToString:@"toggleSecondaryTimelineIndex"]) {
            result = SpliceKit_dualTimelineTogglePanel(@{@"pane": @"secondary", @"panel": @"timelineIndex"});
        } else if ([action isEqualToString:@"toggleSecondaryAudioMeters"]) {
            result = SpliceKit_dualTimelineTogglePanel(@{@"pane": @"secondary", @"panel": @"audioMeters"});
        } else if ([action isEqualToString:@"toggleSecondaryEffectsBrowser"]) {
            result = SpliceKit_dualTimelineTogglePanel(@{@"pane": @"secondary", @"panel": @"effectsBrowser"});
        } else if ([action isEqualToString:@"toggleSecondaryTransitionsBrowser"]) {
            result = SpliceKit_dualTimelineTogglePanel(@{@"pane": @"secondary", @"panel": @"transitionsBrowser"});
        } else {
            result = @{@"error": [NSString stringWithFormat:@"Unknown dual timeline action: %@", action]};
        }
    } else if ([type isEqualToString:@"url_import_prompt"]) {
        [self showURLImportPromptWithDefaultMode:action];
        result = @{@"action": action, @"status": @"started"};
    }

    if (!result) {
        result = @{@"error": [NSString stringWithFormat:@"Unknown command type: %@", type]};
    }

    SpliceKit_log(@"Command palette executed: %@ (%@) -> %@", action, type,
                  result[@"error"] ?: @"ok");
    return result;
}

- (void)executeAIResults:(NSArray<NSDictionary *> *)actions {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self executeActionList:actions];
    });
}

- (void)executeActionList:(NSArray<NSDictionary *> *)actions {
    for (NSDictionary *action in actions) {
        NSString *type = action[@"type"] ?: @"timeline";
        NSString *name = action[@"action"];
        NSNumber *repeatCount = action[@"repeat"];

        // Handle repeat_pattern: loop through inner actions N times
        if ([type isEqualToString:@"repeat_pattern"]) {
            int patternCount = [action[@"count"] intValue];
            NSArray *innerActions = action[@"actions"];
            if (patternCount > 0 && [innerActions isKindOfClass:[NSArray class]]) {
                SpliceKit_log(@"Executing repeat_pattern x%d (%lu inner actions)",
                              patternCount, (unsigned long)innerActions.count);
                for (int p = 0; p < patternCount; p++) {
                    [self executeActionList:innerActions];
                }
            }
            continue;
        }

        // Handle seek: {"type":"seek","seconds":3.0}
        if ([type isEqualToString:@"seek"]) {
            NSNumber *secs = action[@"seconds"];
            if (secs) {
                extern NSDictionary *SpliceKit_handlePlaybackSeek(NSDictionary *params);
                SpliceKit_handlePlaybackSeek(@{@"seconds": secs});
            }
            continue;
        }

        // Handle effect apply: {"type":"effect","name":"Green Screen Keyer"}
        if ([type isEqualToString:@"effect"]) {
            NSString *effectName = FCPPaletteEffectName(action[@"name"]);
            if (effectName) {
                // Select clip first
                [self executeCommand:@"selectClipAtPlayhead" type:@"timeline"];
                [NSThread sleepForTimeInterval:0.1];
                // Apply the effect
                [self executeCommand:effectName type:@"effect_apply_by_name"];
            }
            continue;
        }

        // Handle transition apply: {"type":"transition","name":"Flow"}
        if ([type isEqualToString:@"transition"]) {
            NSString *transitionName = action[@"name"];
            if (transitionName) {
                extern NSDictionary *SpliceKit_handleTransitionsApply(NSDictionary *params);
                SpliceKit_handleTransitionsApply(@{@"name": transitionName});
                SpliceKit_log(@"AI applied transition: %@", transitionName);
            }
            continue;
        }

        // Handle menu command: {"type":"menu","path":["File","New","Project..."]}
        if ([type isEqualToString:@"menu"]) {
            NSArray *menuPath = action[@"path"];
            if ([menuPath isKindOfClass:[NSArray class]] && menuPath.count > 0) {
                extern NSDictionary *SpliceKit_handleMenuExecute(NSDictionary *params);
                NSDictionary *result = SpliceKit_handleMenuExecute(@{@"menuPath": menuPath});
                SpliceKit_log(@"AI executed menu: %@ -> %@", [menuPath componentsJoinedByString:@" > "], result);
            }
            continue;
        }

        int repeats = repeatCount ? repeatCount.intValue : 1;
        if (repeats > 1 && [type isEqualToString:@"playback"] &&
            ([name isEqualToString:@"nextFrame"] || [name isEqualToString:@"prevFrame"] ||
             [name isEqualToString:@"nextFrame10"] || [name isEqualToString:@"prevFrame10"])) {
            NSDictionary *step = @{@"type": type, @"action": name, @"repeat": @(repeats)};
            NSDictionary *response = SpliceKit_handleRequest(@{
                @"method": @"timeline.batchActions", @"params": @{@"actions": @[step]},
            });
            NSArray<NSDictionary *> *errors = response[@"result"][@"errors"];
            SpliceKit_log(@"Command palette executed: %@ x%d (%@) -> %@", name, repeats, type,
                          response[@"error"][@"message"] ?: errors.firstObject[@"error"] ?: @"ok");
            continue;
        }

        for (int i = 0; i < repeats; i++) {
            [self executeCommand:name type:type];
            if (repeats > 1 && i < repeats - 1) {
                [NSThread sleepForTimeInterval:0.03];
            }
        }
    }
}

@end

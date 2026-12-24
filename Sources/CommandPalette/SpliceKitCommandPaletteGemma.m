//
//  SpliceKitCommandPaletteGemma.m
//  Defines the Gemma tool schema, maps tool calls to bridge requests, and runs the multi-turn loop.
//

#import "SpliceKitCommandPaletteInternal.h"

@implementation SpliceKitCommandPalette (Gemma)

- (NSArray *)buildGemmaToolSchema {
    if (self.gemmaToolSchema) return self.gemmaToolSchema;

    // Each tool maps to a bridge method via the lookup in gemmaExecuteTool:arguments:
    NSMutableArray *tools = [NSMutableArray array];

    void (^addTool)(NSString *, NSString *, NSDictionary *) =
        ^(NSString *name, NSString *desc, NSDictionary *params) {
        [tools addObject:@{
            @"type": @"function",
            @"function": @{
                @"name": name,
                @"description": desc,
                @"parameters": params ?: @{@"type": @"object", @"properties": @{}}
            }
        }];
    };

    // Timeline actions
    addTool(@"timeline_action",
        @"Execute a timeline editing action. Actions:\n"
        @"EDITING: blade, bladeAll, delete, cut, copy, paste, undo, redo, joinClips, replaceWithGap, pasteAsConnected, insertGap, insertPlaceholder\n"
        @"SELECTION: selectAll, deselectAll, selectClipAtPlayhead, selectToPlayhead\n"
        @"TRIM: trimToPlayhead, extendEditToPlayhead, trimStart, trimEnd, nudgeLeft, nudgeRight, nudgeUp, nudgeDown\n"
        @"RANGE: setRangeStart, setRangeEnd, clearRange, setClipRange\n"
        @"MARKERS: addMarker, addTodoMarker, addChapterMarker, deleteMarker, deleteMarkersInSelection, nextMarker, previousMarker\n"
        @"NAVIGATION: nextEdit, previousEdit, addTransition\n"
        @"COLOR: addColorBoard, addColorWheels, addColorCurves, addHueSaturation, addEnhanceLightAndColor, balanceColor, matchColor, addMagneticMask, addColorAdjustment, resetColorBoard, smartConform\n"
        @"AUDIO: adjustVolumeUp, adjustVolumeDown, volumeMute, detachAudio, addChannelEQ, enhanceAudio, matchAudio, expandAudio, expandAudioComponents, addAudioFadeIn, addAudioFadeOut\n"
        @"TITLES: addBasicTitle, addBasicLowerThird\n"
        @"SPEED: retimeNormal, retimeFast2x, retimeFast4x, retimeFast8x, retimeFast20x, retimeSlow50, retimeSlow25, retimeSlow10, retimeReverse, retimeHold, freezeFrame, retimeBladeSpeed, retimeSpeedRampToZero, retimeSpeedRampFromZero\n"
        @"CLIPS: solo, disable, createCompoundClip, breakApartClipItems, addAdjustmentClip, liftFromPrimaryStoryline, createStoryline, overwriteToPrimaryStoryline, collapseToConnectedStoryline, renameClip, openClip, changeDuration, synchronizeClips, referenceNewParentClip\n"
        @"EFFECTS: removeEffects, pasteEffects, pasteAttributes, copyAttributes, removeAttributes, autoReframe, showTransformControls, showCropControls\n"
        @"CAPTIONS: addCaption, splitCaption, resolveOverlaps, importCaptions\n"
        @"MULTICAM: createMulticamClip, switchAngle01, switchAngle02, switchAngle03, switchAngle04, cutAndSwitchAngle01, cutAndSwitchAngle02\n"
        @"RATING: favorite, reject, unrate\n"
        @"KEYFRAMES: addKeyframe, deleteKeyframes, removeAllKeyframesFromClip, nextKeyframe, previousKeyframe\n"
        @"VIEW: zoomToFit, zoomIn, zoomOut, verticalZoomToFit, toggleSnapping, toggleSkimming, toggleClipSkimming, toggleInspector, toggleTimeline, toggleTimelineIndex, showAudioLanes, enterFullScreen, increaseClipHeight, decreaseClipHeight, showVideoAnimation, showAudioAnimation, showPrecisionEditor\n"
        @"PROJECT: duplicateProject, snapshotProject, projectProperties, newProject, newEvent, importMedia, find, findAndReplaceTitle, revealInFinder, renderAll, exportXML, analyzeAndFix, recordVoiceover, backgroundTasks, deleteGeneratedFiles, deleteRenderFiles, showPreferences\n"
        @"AUDITION: createAudition, finalizeAudition, nextAuditionPick, previousAuditionPick\n"
        @"STORYLINE: createStoryline, liftFromPrimaryStoryline, overwriteToPrimaryStoryline, collapseToConnectedStoryline",
        @{@"type": @"object",
          @"properties": @{
              @"action": @{@"type": @"string", @"description": @"Action name"}
          },
          @"required": @[@"action"]});

    // Playback actions
    addTool(@"playback_action",
        @"Execute a playback action: playPause, goToStart, goToEnd, nextFrame, prevFrame, nextFrame10, prevFrame10, playAroundCurrent",
        @{@"type": @"object",
          @"properties": @{
              @"action": @{@"type": @"string", @"description": @"Playback action name"}
          },
          @"required": @[@"action"]});

    // Seek
    addTool(@"seek_to_time",
        @"Move playhead to exact time in seconds. Instant — no playback. Use for all time-based positioning.",
        @{@"type": @"object",
          @"properties": @{
              @"seconds": @{@"type": @"number", @"description": @"Time in seconds"}
          },
          @"required": @[@"seconds"]});

    // Timeline state
    addTool(@"get_timeline_clips",
        @"Get all clips on the timeline with positions, durations, and names. Call this first to understand timeline contents.",
        @{@"type": @"object",
          @"properties": @{
              @"limit": @{@"type": @"integer", @"description": @"Max clips to return (default 50)"}
          }});

    // Playhead position
    addTool(@"get_playhead_position",
        @"Get current playhead time, total duration, frame rate, and whether playback is active.",
        @{@"type": @"object", @"properties": @{}});

    // Selected clips
    addTool(@"get_selected_clips",
        @"Get details of currently selected clips in the timeline.",
        @{@"type": @"object", @"properties": @{}});

    // Transitions
    addTool(@"apply_transition",
        @"Apply a transition at the current edit point. Navigate to an edit point first with timeline_action(nextEdit).",
        @{@"type": @"object",
          @"properties": @{
              @"name": @{@"type": @"string", @"description": @"Transition name (e.g. Cross Dissolve, Flow, Wipe)"},
              @"effectID": @{@"type": @"string", @"description": @"Effect ID (alternative to name)"},
              @"freeze_extend": @{@"type": @"boolean", @"description": @"Auto freeze-extend if not enough media handles"}
          }});

    addTool(@"list_transitions",
        @"List available transitions, optionally filtered by name or category.",
        @{@"type": @"object",
          @"properties": @{
              @"filter": @{@"type": @"string", @"description": @"Filter by name or category"}
          }});

    // Effects
    addTool(@"apply_effect",
        @"Apply a video/audio effect to the selected clip. Common effects: "
        @"Gaussian Blur, Sharpen, Green Screen Keyer, Luma Keyer, Vignette, Noise Reduction, Stabilization, "
        @"Black & White, Sepia, Aged Film, Film Grain, Bloom, Glow, Pixellate, Posterize, "
        @"Invert, Flipped, Tilt-Shift, Drop Shadow, Letterbox, Lens Flare, Underwater, Rolling Shutter. "
        @"Use list_effects() to discover all available effects.",
        @{@"type": @"object",
          @"properties": @{
              @"name": @{@"type": @"string", @"description": @"Effect name (e.g. Gaussian Blur, Green Screen Keyer, Vignette)"},
              @"effectID": @{@"type": @"string", @"description": @"Effect ID (alternative to name)"}
          }});

    addTool(@"list_effects",
        @"List available video/audio effects, optionally filtered.",
        @{@"type": @"object",
          @"properties": @{
              @"filter": @{@"type": @"string", @"description": @"Filter by name or category"}
          }});

    addTool(@"get_clip_effects",
        @"Get effects applied to the currently selected clip.",
        @{@"type": @"object", @"properties": @{}});

    // Inspector
    addTool(@"get_inspector_properties",
        @"Read properties of the selected clip (transform, compositing, text, audio, etc).",
        @{@"type": @"object",
          @"properties": @{
              @"section": @{@"type": @"string", @"description": @"Section: transform, compositing, text, audio, or omit for all"}
          }});

    addTool(@"set_inspector_property",
        @"Set a property on the selected clip (opacity, volume, positionX, positionY, rotation, scaleX, scaleY, etc).",
        @{@"type": @"object",
          @"properties": @{
              @"property": @{@"type": @"string", @"description": @"Property name"},
              @"value": @{@"type": @"number", @"description": @"New value"}
          },
          @"required": @[@"property", @"value"]});

    // Menu
    addTool(@"execute_menu_command",
        @"Execute any FCP menu command by menu path (e.g. ['File','New','Project']).",
        @{@"type": @"object",
          @"properties": @{
              @"menu_path": @{@"type": @"array", @"items": @{@"type": @"string"},
                              @"description": @"Menu path from top to bottom"}
          },
          @"required": @[@"menu_path"]});

    // Project
    addTool(@"open_project",
        @"Open a project by name.",
        @{@"type": @"object",
          @"properties": @{
              @"name": @{@"type": @"string", @"description": @"Project name"},
              @"event": @{@"type": @"string", @"description": @"Optional event name to filter by"}
          },
          @"required": @[@"name"]});

    // Transcript
    addTool(@"open_transcript",
        @"Open the transcript panel and transcribe timeline clips.",
        @{@"type": @"object", @"properties": @{}});

    addTool(@"get_transcript",
        @"Get transcribed words with timestamps, speakers, and silences.",
        @{@"type": @"object", @"properties": @{}});

    addTool(@"delete_transcript_silences",
        @"Remove silence gaps from the timeline.",
        @{@"type": @"object",
          @"properties": @{
              @"min_duration": @{@"type": @"number", @"description": @"Only remove silences longer than this (seconds)"}
          }});

    // Captions
    addTool(@"generate_captions",
        @"Generate social media captions on the timeline.",
        @{@"type": @"object",
          @"properties": @{
              @"style": @{@"type": @"string", @"description": @"Style preset: bold_pop, neon_glow, clean_minimal, etc"}
          }});

    // FCPXML
    addTool(@"generate_fcpxml",
        @"Generate FCPXML for import (create projects, gaps, titles, markers).",
        @{@"type": @"object",
          @"properties": @{
              @"project_name": @{@"type": @"string", @"description": @"Project name"},
              @"frame_rate": @{@"type": @"string", @"description": @"Frame rate (24, 25, 30, etc)"},
              @"items": @{@"type": @"string", @"description": @"JSON array of items"}
          },
          @"required": @[@"project_name"]});

    addTool(@"import_fcpxml",
        @"Import FCPXML into FCP.",
        @{@"type": @"object",
          @"properties": @{
              @"xml": @{@"type": @"string", @"description": @"FCPXML content string"},
              @"internal": @{@"type": @"boolean", @"description": @"Use internal import (no dialog)"}
          },
          @"required": @[@"xml"]});

    addTool(@"import_url",
        @"Download a remote media URL, import it into Final Cut Pro, and optionally place it in the timeline.",
        @{@"type": @"object",
          @"properties": @{
              @"url": @{@"type": @"string", @"description": @"Direct media URL or a supported provider URL"},
              @"mode": @{@"type": @"string", @"description": @"import_only, insert_at_playhead, or append_to_timeline"},
              @"title": @{@"type": @"string", @"description": @"Optional clip title override"},
              @"target_event": @{@"type": @"string", @"description": @"Optional event name override"}
          },
          @"required": @[@"url"]});

    addTool(@"export_xml",
        @"Export current project as FCPXML to a file path.",
        @{@"type": @"object",
          @"properties": @{
              @"path": @{@"type": @"string", @"description": @"Output path (default /tmp/splicekit_export.fcpxml)"}
          }});

    // Scene detection
    addTool(@"detect_scene_changes",
        @"Detect scene changes in the timeline. Can add markers or blade at cuts.",
        @{@"type": @"object",
          @"properties": @{
              @"threshold": @{@"type": @"number", @"description": @"Sensitivity (0.0-1.0, lower=more sensitive)"},
              @"action": @{@"type": @"string", @"description": @"'markers' to add markers, 'blade' to cut at changes"}
          }});

    // Panels/View
    addTool(@"toggle_panel",
        @"Show or hide a panel: videoScopes, inspector, effectsBrowser, timeline, timelineIndex.",
        @{@"type": @"object",
          @"properties": @{
              @"panel": @{@"type": @"string", @"description": @"Panel name"}
          },
          @"required": @[@"panel"]});

    // Viewer
    addTool(@"capture_viewer",
        @"Take a screenshot of the FCP viewer.",
        @{@"type": @"object",
          @"properties": @{
              @"path": @{@"type": @"string", @"description": @"Output path (default /tmp/splicekit_viewer.png)"}
          }});

    addTool(@"capture_timeline",
        @"Take a screenshot of the FCP timeline.",
        @{@"type": @"object",
          @"properties": @{
              @"path": @{@"type": @"string", @"description": @"Output path (default /tmp/splicekit_timeline.png)"}
          }});

    addTool(@"background_render_status",
        @"Get live background-render state including low-overhead mode, queue concurrency, and relevant defaults.",
        @{@"type": @"object", @"properties": @{}});

    addTool(@"background_render_control",
        @"Temporarily reduce background-render impact while editing. "
        @"Use action='hold_off' to delay background-render auto-start, or action='low_overhead' to enter FCP's internal low-overhead mode.",
        @{@"type": @"object",
          @"properties": @{
              @"action": @{@"type": @"string", @"description": @"hold_off or low_overhead"},
              @"seconds": @{@"type": @"number", @"description": @"Duration in seconds"}
          },
          @"required": @[@"action", @"seconds"]});

    // Batch actions
    addTool(@"batch_timeline_actions",
        @"Execute multiple timeline/playback actions in sequence. Each action: {type:'timeline'|'playback'|'seek', action:'name', repeat:N, seconds:N}.",
        @{@"type": @"object",
          @"properties": @{
              @"actions": @{@"type": @"string", @"description": @"JSON array of action objects"}
          },
          @"required": @[@"actions"]});

    // Batch blade — the fastest way to make many cuts
    addTool(@"blade_at_times",
        @"Blade (cut) the timeline at multiple times in one call. For repetitive cuts (e.g. every 3s), compute all times and pass them as an array. Example: [3.0, 6.0, 9.0, 12.0]",
        @{@"type": @"object",
          @"properties": @{
              @"times": @{@"type": @"string", @"description": @"JSON array of times in seconds, e.g. [3.0, 6.0, 9.0]"}
          },
          @"required": @[@"times"]});

    // Lane selection
    addTool(@"select_clip_in_lane",
        @"Select a clip in a specific lane (connected clips). Lane 0 = primary, 1 = above, -1 = below.",
        @{@"type": @"object",
          @"properties": @{
              @"lane": @{@"type": @"integer", @"description": @"Lane number (0=primary, positive=above, negative=below)"}
          },
          @"required": @[@"lane"]});

    // Roles
    addTool(@"assign_role",
        @"Assign a role to the selected clip.",
        @{@"type": @"object",
          @"properties": @{
              @"type": @{@"type": @"string", @"description": @"Role type: audio or video"},
              @"role": @{@"type": @"string", @"description": @"Role name (e.g. Dialogue, Music, Titles)"}
          },
          @"required": @[@"type", @"role"]});

    // Share/Export
    addTool(@"share_project",
        @"Export the project using a share destination.",
        @{@"type": @"object",
          @"properties": @{
              @"destination": @{@"type": @"string", @"description": @"Share destination name (default: default destination)"}
          }});

    // Timeline range
    addTool(@"set_timeline_range",
        @"Set the in/out range on the timeline.",
        @{@"type": @"object",
          @"properties": @{
              @"start_seconds": @{@"type": @"number", @"description": @"Range start in seconds"},
              @"end_seconds": @{@"type": @"number", @"description": @"Range end in seconds"}
          },
          @"required": @[@"start_seconds", @"end_seconds"]});

    // Markers at times
    addTool(@"add_markers_at_times",
        @"Add markers at specific times (seconds). More efficient than seeking + adding one at a time.",
        @{@"type": @"object",
          @"properties": @{
              @"times": @{@"type": @"array", @"items": @{@"type": @"number"},
                          @"description": @"Array of times in seconds"},
              @"name": @{@"type": @"string", @"description": @"Marker name"},
              @"kind": @{@"type": @"string", @"description": @"Marker kind: standard, todo, chapter"}
          },
          @"required": @[@"times"]});

    // Analyze timeline
    addTool(@"analyze_timeline",
        @"Analyze timeline for pacing, flash frames, clip statistics.",
        @{@"type": @"object", @"properties": @{}});

    self.gemmaToolSchema = tools;
    return tools;
}

// Static mapping from Gemma tool names to bridge methods
static NSDictionary *SpliceKit_gemmaToolBridgeMap(void) {
    static NSDictionary *map = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        map = @{
            @"timeline_action":          @"timeline.action",
            @"playback_action":          @"playback.action",
            @"seek_to_time":             @"playback.seekToTime",
            @"get_timeline_clips":       @"timeline.getDetailedState",
            @"get_playhead_position":    @"playback.getPosition",
            @"get_selected_clips":       @"timeline.getSelectedClips",
            @"apply_transition":         @"transitions.apply",
            @"list_transitions":         @"transitions.list",
            @"apply_effect":             @"effects.apply",
            @"list_effects":             @"effects.list",
            @"get_clip_effects":         @"effects.getClipEffects",
            @"get_inspector_properties": @"inspector.get",
            @"set_inspector_property":   @"inspector.set",
            @"execute_menu_command":      @"menu.execute",
            @"open_project":             @"project.open",
            @"open_transcript":          @"transcript.open",
            @"get_transcript":           @"transcript.get",
            @"delete_transcript_silences": @"transcript.deleteSilences",
            @"generate_captions":        @"captions.generate",
            @"generate_fcpxml":          @"fcpxml.generate",
            @"import_fcpxml":            @"fcpxml.import",
            @"import_url":               @"urlImport.import",
            @"export_xml":               @"fcpxml.export",
            @"detect_scene_changes":     @"scene.detect",
            @"toggle_panel":             @"view.toggle",
            @"capture_viewer":           @"viewer.capture",
            @"capture_timeline":         @"timeline.capture",
            @"background_render_status": @"backgroundRender.status",
            @"background_render_control": @"backgroundRender.control",
            @"batch_timeline_actions":   @"timeline.batchActions",
            @"blade_at_times":           @"timeline.bladeAtTimes",
            @"select_clip_in_lane":      @"timeline.selectClipInLane",
            @"assign_role":              @"roles.assign",
            @"share_project":            @"share.export",
            @"set_timeline_range":       @"timeline.setRange",
            @"add_markers_at_times":     @"timeline.addMarkers",
            @"analyze_timeline":         @"timeline.analyze",
        };
    });
    return map;
}

// Map Gemma tool arguments to bridge params (some need key remapping)
static NSDictionary *SpliceKit_gemmaMapArgs(NSString *toolName, NSDictionary *args) {
    if (!args) return @{};
    NSMutableDictionary *mapped = [args mutableCopy];

    // Remap keys where the tool schema uses different names than the bridge
    if ([toolName isEqualToString:@"execute_menu_command"]) {
        if (mapped[@"menu_path"]) {
            mapped[@"menuPath"] = mapped[@"menu_path"];
            [mapped removeObjectForKey:@"menu_path"];
        }
    } else if ([toolName isEqualToString:@"set_inspector_property"]) {
        // Bridge expects: property -> property, value -> value (same names)
    } else if ([toolName isEqualToString:@"get_inspector_properties"]) {
        // Bridge expects: section -> section (same)
    } else if ([toolName isEqualToString:@"toggle_panel"]) {
        // Bridge expects: panel -> panel (same)
    } else if ([toolName isEqualToString:@"seek_to_time"]) {
        // Bridge expects: seconds -> seconds (same)
    } else if ([toolName isEqualToString:@"delete_transcript_silences"]) {
        if (mapped[@"min_duration"]) {
            mapped[@"minDuration"] = mapped[@"min_duration"];
            [mapped removeObjectForKey:@"min_duration"];
        }
    } else if ([toolName isEqualToString:@"set_timeline_range"]) {
        if (mapped[@"start_seconds"]) {
            mapped[@"startSeconds"] = mapped[@"start_seconds"];
            [mapped removeObjectForKey:@"start_seconds"];
        }
        if (mapped[@"end_seconds"]) {
            mapped[@"endSeconds"] = mapped[@"end_seconds"];
            [mapped removeObjectForKey:@"end_seconds"];
        }
    } else if ([toolName isEqualToString:@"add_markers_at_times"]) {
        // Bridge expects same keys
    } else if ([toolName isEqualToString:@"generate_fcpxml"]) {
        if (mapped[@"project_name"]) {
            mapped[@"projectName"] = mapped[@"project_name"];
            [mapped removeObjectForKey:@"project_name"];
        }
        if (mapped[@"frame_rate"]) {
            mapped[@"frameRate"] = mapped[@"frame_rate"];
            [mapped removeObjectForKey:@"frame_rate"];
        }
    } else if ([toolName isEqualToString:@"batch_timeline_actions"]) {
        // Parse actions JSON string to array if needed
        if ([mapped[@"actions"] isKindOfClass:[NSString class]]) {
            NSData *d = [(NSString *)mapped[@"actions"] dataUsingEncoding:NSUTF8StringEncoding];
            NSArray *arr = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
            if (arr) mapped[@"actions"] = arr;
        }
    } else if ([toolName isEqualToString:@"blade_at_times"]) {
        // Parse times JSON string to array if needed
        if ([mapped[@"times"] isKindOfClass:[NSString class]]) {
            NSData *d = [(NSString *)mapped[@"times"] dataUsingEncoding:NSUTF8StringEncoding];
            NSArray *arr = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
            if (arr) mapped[@"times"] = arr;
        }
    } else if ([toolName isEqualToString:@"select_clip_in_lane"]) {
        // Bridge expects: lane -> lane (same)
    } else if ([toolName isEqualToString:@"assign_role"]) {
        // Bridge expects: type -> type, role -> role (same)
    } else if ([toolName isEqualToString:@"share_project"]) {
        // Bridge expects: destination -> destination (same)
    } else if ([toolName isEqualToString:@"apply_effect"]) {
        mapped[@"name"] = FCPPaletteEffectName(mapped[@"name"]);
    } else if ([toolName isEqualToString:@"apply_transition"]) {
        if (mapped[@"freeze_extend"]) {
            mapped[@"freezeExtend"] = mapped[@"freeze_extend"];
            [mapped removeObjectForKey:@"freeze_extend"];
        }
    }
    return mapped;
}

- (NSDictionary *)gemmaExecuteTool:(NSString *)toolName arguments:(NSDictionary *)args {
    NSDictionary *bridgeMap = SpliceKit_gemmaToolBridgeMap();
    NSString *bridgeMethod = bridgeMap[toolName];
    if (!bridgeMethod) {
        return @{@"error": [NSString stringWithFormat:@"Unknown tool: %@", toolName]};
    }

    NSDictionary *mappedArgs = SpliceKit_gemmaMapArgs(toolName, args);
    NSDictionary *request = @{@"method": bridgeMethod, @"params": mappedArgs};
    NSDictionary *result = SpliceKit_handleRequest(request);
    return result ?: @{@"error": @"No response from bridge"};
}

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

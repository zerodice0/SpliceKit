//
//  SpliceKitCommandPaletteGemmaTools.m
//  Defines Gemma tool schemas and dispatches tool calls to the bridge.
//

#import "SpliceKitCommandPaletteInternal.h"

@implementation SpliceKitCommandPalette (GemmaTools)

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

@end

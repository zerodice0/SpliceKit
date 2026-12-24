//
//  SpliceKitLuaModuleActions.m
//  Resolves dynamic timeline and playback actions through the module's __index fallback.
//

#import "SpliceKitLuaInternal.h"

// ============================================================================
#pragma mark - sk Module: __index Metamethod (snake_case → camelCase Fallback)
// ============================================================================

// Maps snake_case names to camelCase timeline/playback action names
static NSDictionary *sSnakeToCamelMap = nil;

static void SpliceKitLua_buildSnakeMap(void) {
    if (sSnakeToCamelMap) return;
    sSnakeToCamelMap = @{
        // Timeline actions
        @"blade_all": @"bladeAll",
        @"add_marker": @"addMarker",
        @"add_todo_marker": @"addTodoMarker",
        @"add_chapter_marker": @"addChapterMarker",
        @"delete_marker": @"deleteMarker",
        @"next_marker": @"nextMarker",
        @"previous_marker": @"previousMarker",
        @"add_transition": @"addTransition",
        @"next_edit": @"nextEdit",
        @"previous_edit": @"previousEdit",
        @"select_clip": @"selectClipAtPlayhead",
        @"select_clip_at_playhead": @"selectClipAtPlayhead",
        @"select_to_playhead": @"selectToPlayhead",
        @"select_all": @"selectAll",
        @"deselect_all": @"deselectAll",
        @"delete_selection": @"delete",
        @"paste_as_connected": @"pasteAsConnected",
        @"replace_with_gap": @"replaceWithGap",
        @"copy_timecode": @"copyTimecode",
        @"insert_gap": @"insertGap",
        @"insert_placeholder": @"insertPlaceholder",
        @"trim_to_playhead": @"trimToPlayhead",
        @"extend_edit": @"extendEditToPlayhead",
        @"join_clips": @"joinClips",
        @"nudge_left": @"nudgeLeft",
        @"nudge_right": @"nudgeRight",
        @"nudge_up": @"nudgeUp",
        @"nudge_down": @"nudgeDown",
        @"add_color_board": @"addColorBoard",
        @"add_color_wheels": @"addColorWheels",
        @"add_color_curves": @"addColorCurves",
        @"color_board": @"addColorBoard",
        @"color_wheels": @"addColorWheels",
        @"color_curves": @"addColorCurves",
        @"balance_color": @"balanceColor",
        @"match_color": @"matchColor",
        @"add_basic_title": @"addBasicTitle",
        @"add_basic_lower_third": @"addBasicLowerThird",
        @"freeze_frame": @"freezeFrame",
        @"retime_normal": @"retimeNormal",
        @"retime_slow_50": @"retimeSlow50",
        @"retime_slow_25": @"retimeSlow25",
        @"retime_fast_2x": @"retimeFast2x",
        @"retime_fast_4x": @"retimeFast4x",
        @"retime_reverse": @"retimeReverse",
        @"detach_audio": @"detachAudio",
        @"expand_audio": @"expandAudio",
        @"create_compound_clip": @"createCompoundClip",
        @"create_storyline": @"createStoryline",
        @"create_audition": @"createAudition",
        @"add_keyframe": @"addKeyframe",
        @"set_range_start": @"setRangeStart",
        @"set_range_end": @"setRangeEnd",
        @"clear_range": @"clearRange",
        @"zoom_to_fit": @"zoomToFit",
        @"zoom_in": @"zoomIn",
        @"zoom_out": @"zoomOut",
        @"toggle_snapping": @"toggleSnapping",
        @"duplicate_project": @"duplicateProject",
        @"export_xml": @"exportXML",
        @"find": @"find",
        @"render_all": @"renderAll",
        @"render_selection": @"renderSelection",

        // Playback actions
        @"go_to_start": @"goToStart",
        @"go_to_end": @"goToEnd",
        @"next_frame": @"nextFrame",
        @"prev_frame": @"prevFrame",
        @"play_pause": @"playPause",
        @"play_around": @"playAroundCurrent",
    };
}

// Timeline actions that we recognize (for __index fallback)
static NSSet *sTimelineActions = nil;
static NSSet *sPlaybackActions = nil;

static void SpliceKitLua_buildActionSets(void) {
    if (sTimelineActions) return;
    sTimelineActions = [NSSet setWithArray:@[
        @"blade", @"bladeAll",
        @"addMarker", @"addTodoMarker", @"addChapterMarker", @"deleteMarker",
        @"nextMarker", @"previousMarker", @"deleteMarkersInSelection",
        @"addTransition",
        @"nextEdit", @"previousEdit", @"selectClipAtPlayhead", @"selectToPlayhead",
        @"selectAll", @"deselectAll",
        @"delete", @"cut", @"copy", @"paste", @"undo", @"redo",
        @"pasteAsConnected", @"replaceWithGap", @"copyTimecode",
        @"connectToPrimaryStoryline", @"insertEdit", @"appendEdit", @"overwriteEdit",
        @"pasteEffects", @"pasteAttributes", @"removeAttributes", @"copyAttributes", @"removeEffects",
        @"insertGap", @"insertPlaceholder", @"addAdjustmentClip",
        @"trimToPlayhead", @"extendEditToPlayhead", @"trimStart", @"trimEnd",
        @"joinClips", @"nudgeLeft", @"nudgeRight", @"nudgeUp", @"nudgeDown",
        @"addColorBoard", @"addColorWheels", @"addColorCurves", @"addColorAdjustment",
        @"addHueSaturation", @"addEnhanceLightAndColor", @"balanceColor", @"matchColor",
        @"addMagneticMask", @"smartConform",
        @"adjustVolumeUp", @"adjustVolumeDown",
        @"expandAudio", @"expandAudioComponents", @"addChannelEQ", @"enhanceAudio",
        @"matchAudio", @"detachAudio",
        @"addBasicTitle", @"addBasicLowerThird",
        @"retimeNormal", @"retimeFast2x", @"retimeFast4x", @"retimeFast8x", @"retimeFast20x",
        @"retimeSlow50", @"retimeSlow25", @"retimeSlow10",
        @"retimeReverse", @"retimeHold", @"freezeFrame",
        @"retimeBladeSpeed", @"retimeSpeedRampToZero", @"retimeSpeedRampFromZero",
        @"addKeyframe", @"deleteKeyframes", @"nextKeyframe", @"previousKeyframe",
        @"favorite", @"reject", @"unrate",
        @"setRangeStart", @"setRangeEnd", @"clearRange", @"setClipRange",
        @"solo", @"disable", @"createCompoundClip", @"autoReframe",
        @"breakApartClipItems", @"synchronizeClips", @"openClip", @"renameClip",
        @"changeDuration",
        @"createStoryline", @"liftFromPrimaryStoryline", @"overwriteToPrimaryStoryline",
        @"collapseToConnectedStoryline",
        @"createAudition", @"finalizeAudition", @"nextAuditionPick", @"previousAuditionPick",
        @"addCaption", @"splitCaption", @"resolveOverlaps",
        @"createMulticamClip",
        @"zoomToFit", @"zoomIn", @"zoomOut", @"verticalZoomToFit",
        @"toggleSnapping", @"toggleSkimming",
        @"toggleInspector", @"toggleTimeline", @"toggleTimelineIndex",
        @"duplicateProject", @"snapshotProject", @"projectProperties",
        @"closeLibrary", @"renderSelection", @"renderAll",
        @"exportXML", @"shareSelection",
        @"find", @"findAndReplaceTitle",
        @"revealInBrowser", @"revealInFinder",
    ]];

    sPlaybackActions = [NSSet setWithArray:@[
        @"playPause", @"goToStart", @"goToEnd",
        @"nextFrame", @"prevFrame", @"nextFrame10", @"prevFrame10",
        @"playAroundCurrent",
    ]];
}

SK_LUA_BRIDGE(static, sk_dynamic_timeline_action) {
    NSString *action = SpliceKitLua_stringAt(L, lua_upvalueindex(1));
    if (!action) [NSException raise:NSInvalidArgumentException format:@"Invalid timeline action"];
    NSDictionary *params = @{@"action": action};
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(params);
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

SK_LUA_BRIDGE(static, sk_dynamic_playback_action) {
    NSString *action = SpliceKitLua_stringAt(L, lua_upvalueindex(1));
    if (!action) [NSException raise:NSInvalidArgumentException format:@"Invalid playback action"];
    NSDictionary *params = @{@"action": action};
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handlePlayback(params);
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int SpliceKitLua_makeActionClosure(lua_State *L) {
    const lua_CFunction *action = lua_touserdata(L, 1);
    lua_pushvalue(L, 2);
    lua_pushcclosure(L, *action, 1);
    return 1;
}

// Resolve known timeline and playback actions for sk.something.
SK_LUA_BRIDGE(, sk_index) {
    NSString *name = SpliceKitLua_checkString(L, 2);

    SpliceKitLua_buildSnakeMap();
    SpliceKitLua_buildActionSets();

    // Check snake_case map first
    NSString *mapped = sSnakeToCamelMap[name];
    NSString *actionName = mapped ?: name;

    lua_CFunction action = NULL;
    if ([sTimelineActions containsObject:actionName]) action = sk_dynamic_timeline_action;
    else if ([sPlaybackActions containsObject:actionName]) action = sk_dynamic_playback_action;

    if (action) {
        SpliceKitLua_pushValue(L, actionName);
        SpliceKitLua_protect(L, SpliceKitLua_makeActionClosure, &action, 1, 1);
    } else {
        lua_pushnil(L);
    }
    return 1;
}

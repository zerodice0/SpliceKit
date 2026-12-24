//
//  SpliceKitLuaModule.m
//  Registers the sk module and calls SpliceKit handlers directly. Resolves
//  dynamic timeline and playback actions through the module's __index fallback.
//

#import "SpliceKitLuaInternal.h"

// ============================================================================
#pragma mark - Extern Declarations (handlers in Sources/Server)
// ============================================================================

// Non-static handlers we call directly for hot-path operations
extern NSDictionary *SpliceKit_handleTimelineAction(NSDictionary *params);
extern NSDictionary *SpliceKit_handlePlayback(NSDictionary *params);
extern NSDictionary *SpliceKit_handlePlaybackSeek(NSDictionary *params);
extern NSDictionary *SpliceKit_handlePlaybackGetPosition(NSDictionary *params);
extern NSDictionary *SpliceKit_handleTimelineGetDetailedState(NSDictionary *params);
extern NSDictionary *SpliceKit_handleDirectTimelineAction(NSDictionary *params);

// The universal dispatcher — routes any method to its handler
extern NSDictionary *SpliceKit_handleRequest(NSDictionary *request);

// ============================================================================
#pragma mark - Helper: Call Handler on Main Thread
// ============================================================================

static NSDictionary *SpliceKitLua_bridgeError(NSException *exception) {
    // Main-thread timeouts already carry "not started" or "still running".
    return @{@"error": exception.reason ?: exception.name};
}

static NSDictionary *SpliceKitLua_callUIHandler(BOOL changesUI, NSDictionary *(^handler)(void)) {
    __block NSDictionary *result = nil;
    @try {
        SpliceKit_prepareRPCUI();
        SpliceKit_executeOnMainThread(^{
            result = handler();
        });
        return result;
    } @catch (NSException *exception) {
        // Never unwind through lua_pcall or the dispatch_sync that owns it.
        return SpliceKitLua_bridgeError(exception);
    } @finally {
        BOOL *dialogCheck = SpliceKit_getRPCDialogCheck();
        if (changesUI && dialogCheck) *dialogCheck = NO;
    }
}

static NSDictionary *SpliceKitLua_callHandler(NSDictionary *(^handler)(void)) {
    return SpliceKitLua_callUIHandler(YES, handler);
}

// RPC handlers arrange their own main-thread hops. Keep the routing on the
// Lua queue so nested requests share the script's preflight state.
static NSDictionary *SpliceKitLua_request(NSDictionary *request) {
    @try {
        return SpliceKit_handleRequest(request);
    } @catch (NSException *exception) {
        return SpliceKitLua_bridgeError(exception);
    }
}

// ============================================================================
#pragma mark - sk Module: Bridge Functions
// ============================================================================

// --- Timeline Actions ---

// Generic timeline action: sk.timeline(action) or individual wrappers
static int sk_timeline_action(lua_State *L) {
    const char *action = luaL_checkstring(L, 1);
    NSDictionary *params = @{@"action": @(action)};
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(params);
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

// --- Playback Actions ---
static int sk_playback_action(lua_State *L) {
    const char *action = luaL_checkstring(L, 1);
    NSDictionary *params = @{@"action": @(action)};
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handlePlayback(params);
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

// --- Convenience Wrappers ---
static int sk_blade(lua_State *L) {
    (void)L;
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(@{@"action": @"blade"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_undo(lua_State *L) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(@{@"action": @"undo"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_redo(lua_State *L) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(@{@"action": @"redo"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_play(lua_State *L) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handlePlayback(@{@"action": @"playPause"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_go_to_start(lua_State *L) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handlePlayback(@{@"action": @"goToStart"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_go_to_end(lua_State *L) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handlePlayback(@{@"action": @"goToEnd"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_step_frames(lua_State *L, NSString *action) {
    int count = (int)luaL_optinteger(L, 1, 1);
    if (count <= 0) {
        lua_pushnil(L);
        return 1;
    }

    NSDictionary *result;
    if (count == 1) {
        result = SpliceKitLua_callHandler(^{
            return SpliceKit_handlePlayback(@{@"action": action});
        });
    } else {
        NSDictionary *step = @{@"type": @"playback", @"action": action, @"repeat": @(count)};
        NSDictionary *response = SpliceKitLua_request(@{
            @"method": @"timeline.batchActions", @"params": @{@"actions": @[step]},
        });
        BOOL *dialogCheck = SpliceKit_getRPCDialogCheck();
        if (dialogCheck) *dialogCheck = NO;

        // Keep the Lua return value shaped like the original single action.
        NSArray<NSDictionary *> *errors = response[@"result"][@"errors"];
        id rpcError = response[@"error"];
        NSString *error = [rpcError isKindOfClass:[NSDictionary class]] ? rpcError[@"message"] : rpcError;
        error = error ?: errors.firstObject[@"error"];
        NSString *selector = [action isEqualToString:@"nextFrame"] ? @"stepForward:" : @"stepBackward:";
        result = error ? @{@"error": error} : @{@"action": selector, @"status": @"ok"};
    }
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_next_frame(lua_State *L) {
    return sk_step_frames(L, @"nextFrame");
}

static int sk_prev_frame(lua_State *L) {
    return sk_step_frames(L, @"prevFrame");
}

static int sk_seek(lua_State *L) {
    NSMutableDictionary *params = [NSMutableDictionary dictionary];
    if (lua_isnumber(L, 1)) {
        params[@"seconds"] = @(lua_tonumber(L, 1));
    } else {
        params[@"timecode"] = @(luaL_checkstring(L, 1));
    }
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handlePlaybackSeek(params);
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_select_clip(lua_State *L) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(@{@"action": @"selectClipAtPlayhead"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_add_marker(lua_State *L) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(@{@"action": @"addMarker"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_color_board(lua_State *L) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(@{@"action": @"addColorBoard"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

// --- State Queries ---
static int sk_clips(lua_State *L) {
    // Return the detailed state with full item list — this is what scripts need
    // to iterate over clips, get durations, positions, etc.
    NSDictionary *result = SpliceKitLua_callUIHandler(NO, ^{
        return SpliceKit_handleTimelineGetDetailedState(@{});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_position(lua_State *L) {
    NSDictionary *result = SpliceKitLua_callUIHandler(NO, ^{
        return SpliceKit_handlePlaybackGetPosition(@{});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_selected(lua_State *L) {
    NSDictionary *request = @{
        @"method": @"selection.getSelectedClips",
        @"params": @{}
    };
    NSDictionary *result = SpliceKitLua_request(request);
    id inner = result[@"result"];
    SpliceKitLua_pushValue(L, inner ?: result);
    return 1;
}

// --- URL Import ---
static int sk_import_url(lua_State *L) {
    const char *url = luaL_checkstring(L, 1);
    NSMutableDictionary *params = [NSMutableDictionary dictionaryWithObject:@(url) forKey:@"url"];
    if (lua_istable(L, 2)) {
        NSDictionary *options = SpliceKitLua_toNSDictionary(L, 2);
        if (options) [params addEntriesFromDictionary:options];
    }
    NSDictionary *response = SpliceKitLua_request(@{
        @"method": @"urlImport.import",
        @"params": params
    });
    id result = response[@"result"];
    SpliceKitLua_pushValue(L, result ?: response);
    return 1;
}

static int sk_import_url_start(lua_State *L) {
    const char *url = luaL_checkstring(L, 1);
    NSMutableDictionary *params = [NSMutableDictionary dictionaryWithObject:@(url) forKey:@"url"];
    if (lua_istable(L, 2)) {
        NSDictionary *options = SpliceKitLua_toNSDictionary(L, 2);
        if (options) [params addEntriesFromDictionary:options];
    }
    NSDictionary *response = SpliceKitLua_request(@{
        @"method": @"urlImport.start",
        @"params": params
    });
    id result = response[@"result"];
    SpliceKitLua_pushValue(L, result ?: response);
    return 1;
}

static int sk_import_url_status(lua_State *L) {
    const char *jobID = luaL_checkstring(L, 1);
    NSDictionary *response = SpliceKitLua_request(@{
        @"method": @"urlImport.status",
        @"params": @{@"job_id": @(jobID)}
    });
    id result = response[@"result"];
    SpliceKitLua_pushValue(L, result ?: response);
    return 1;
}

static int sk_import_url_cancel(lua_State *L) {
    const char *jobID = luaL_checkstring(L, 1);
    NSDictionary *response = SpliceKitLua_request(@{
        @"method": @"urlImport.cancel",
        @"params": @{@"job_id": @(jobID)}
    });
    id result = response[@"result"];
    SpliceKitLua_pushValue(L, result ?: response);
    return 1;
}

// --- Generic RPC Passthrough ---

// sk.rpc("method.name", {param = value}) → calls any RPC method
static int sk_rpc(lua_State *L) {
    const char *method = luaL_checkstring(L, 1);
    NSDictionary *params = @{};
    if (lua_istable(L, 2)) {
        params = SpliceKitLua_toNSDictionary(L, 2) ?: @{};
    }
    NSDictionary *request = @{
        @"method": @(method),
        @"params": params
    };
    NSDictionary *response = SpliceKitLua_request(request);
    id result = response[@"result"];
    SpliceKitLua_pushValue(L, result ?: response);
    return 1;
}

// --- ObjC Bridge ---

// sk.eval("NSApp.delegate._targetLibrary.displayName")
static int sk_eval(lua_State *L) {
    const char *expr = luaL_checkstring(L, 1);
    NSDictionary *request = @{
        @"method": @"debug.eval",
        @"params": @{@"expression": @(expr)}
    };
    NSDictionary *response = SpliceKitLua_request(request);
    id result = response[@"result"];
    SpliceKitLua_pushValue(L, result ?: response);
    return 1;
}

// sk.call("FFLibraryDocument", "copyActiveLibraries")
// sk.call(handle, "methodName:", {args})
static int sk_call(lua_State *L) {
    const char *target = luaL_checkstring(L, 1);
    const char *selector = luaL_optstring(L, 2, NULL);

    NSMutableDictionary *params = [NSMutableDictionary dictionary];

    // Determine if target is a handle or a class name
    if (strncmp(target, "obj_", 4) == 0) {
        params[@"target"] = @(target);
    } else {
        params[@"className"] = @(target);
    }

    if (selector) {
        params[@"selector"] = @(selector);
    }

    // Args table (optional 3rd argument)
    if (lua_istable(L, 3)) {
        NSArray *args = SpliceKitLua_toNSArray(L, 3);
        if (args) params[@"args"] = args;
    }

    // Always return a handle for objects
    params[@"returnHandle"] = @YES;

    NSDictionary *request = @{
        @"method": @"system.callMethodWithArgs",
        @"params": params
    };
    NSDictionary *response = SpliceKitLua_request(request);
    id result = response[@"result"];
    SpliceKitLua_pushValue(L, result ?: response);
    return 1;
}

// sk.release(handle) — release an object handle
static int sk_release(lua_State *L) {
    const char *handle = luaL_checkstring(L, 1);
    NSDictionary *request = @{
        @"method": @"object.release",
        @"params": @{@"handle": @(handle)}
    };
    NSDictionary *response = SpliceKitLua_request(request);
    SpliceKitLua_pushValue(L, response[@"result"] ?: response);
    return 1;
}

// sk.release_all() — release all handles
static int sk_release_all(lua_State *L) {
    NSDictionary *request = @{
        @"method": @"object.releaseAll",
        @"params": @{}
    };
    NSDictionary *response = SpliceKitLua_request(request);
    SpliceKitLua_pushValue(L, response[@"result"] ?: response);
    return 1;
}

// --- Logging ---
static int sk_log(lua_State *L) {
    const char *msg = luaL_checkstring(L, 1);
    SpliceKit_log(@"[Lua] %s", msg);
    return 0;
}

// --- Sleep ---
static int sk_sleep(lua_State *L) {
    double seconds = luaL_checknumber(L, 1);
    if (seconds > 0 && seconds < 60) {
        usleep((useconds_t)(seconds * 1000000));
    }
    return 0;
}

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

// C function closures for __index (ObjC blocks can't be used as lua_CFunction)
static int sk_dynamic_timeline_action(lua_State *L) {
    const char *action = lua_tostring(L, lua_upvalueindex(1));
    NSDictionary *params = @{@"action": @(action)};
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(params);
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_dynamic_playback_action(lua_State *L) {
    const char *action = lua_tostring(L, lua_upvalueindex(1));
    NSDictionary *params = @{@"action": @(action)};
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handlePlayback(params);
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

// __index metamethod: when sk.something is accessed and it's not in the table,
// check if it maps to a timeline or playback action, and return a closure.
static int sk_index(lua_State *L) {
    const char *key = luaL_checkstring(L, 2);
    NSString *name = @(key);

    SpliceKitLua_buildSnakeMap();
    SpliceKitLua_buildActionSets();

    // Check snake_case map first
    NSString *mapped = sSnakeToCamelMap[name];
    NSString *actionName = mapped ?: name;

    if ([sTimelineActions containsObject:actionName]) {
        lua_pushstring(L, [actionName UTF8String]);
        lua_pushcclosure(L, sk_dynamic_timeline_action, 1);
        return 1;
    }

    if ([sPlaybackActions containsObject:actionName]) {
        lua_pushstring(L, [actionName UTF8String]);
        lua_pushcclosure(L, sk_dynamic_playback_action, 1);
        return 1;
    }

    lua_pushnil(L);
    return 1;
}

// ============================================================================
#pragma mark - sk Module Registration
// ============================================================================
static const luaL_Reg sk_functions[] = {
    // Explicit convenience functions
    {"blade",           sk_blade},
    {"undo",            sk_undo},
    {"redo",            sk_redo},
    {"play",            sk_play},
    {"go_to_start",     sk_go_to_start},
    {"go_to_end",       sk_go_to_end},
    {"next_frame",      sk_next_frame},
    {"prev_frame",      sk_prev_frame},
    {"seek",            sk_seek},
    {"select_clip",     sk_select_clip},
    {"add_marker",      sk_add_marker},
    {"color_board",     sk_color_board},

    // State queries
    {"clips",           sk_clips},
    {"position",        sk_position},
    {"selected",        sk_selected},
    {"import_url",      sk_import_url},
    {"import_url_start", sk_import_url_start},
    {"import_url_status", sk_import_url_status},
    {"import_url_cancel", sk_import_url_cancel},

    // Generic access
    {"timeline",        sk_timeline_action},
    {"playback",        sk_playback_action},
    {"rpc",             sk_rpc},

    // ObjC bridge
    {"eval",            sk_eval},
    {"call",            sk_call},
    {"release",         sk_release},
    {"release_all",     sk_release_all},

    // Utility
    {"log",             sk_log},
    {"sleep",           sk_sleep},
    {"wait",            sk_sleep},  // alias

    // UI
    {"alert",           sk_alert},
    {"toast",           sk_toast},
    {"prompt",          sk_prompt},

    // Plugin registration
    {"register",        sk_register_method},
    {"unregister",      sk_unregister_method},
    {"plugin_data_path", sk_plugin_data_path},
    {"get_config",      sk_get_config},
    {"set_config",      sk_set_config},

    {NULL, NULL}
};

void SpliceKitLua_registerSkModule(lua_State *L) {
    luaL_newlib(L, sk_functions);

    // Set up __index metamethod for snake_case → camelCase fallback
    lua_createtable(L, 0, 1);
    lua_pushcfunction(L, sk_index);
    lua_setfield(L, -2, "__index");
    lua_setmetatable(L, -2);

    lua_setglobal(L, "sk");
}

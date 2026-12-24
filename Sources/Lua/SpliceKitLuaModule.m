//
//  SpliceKitLuaModule.m
//  Registers the sk module and calls SpliceKit handlers directly.
//

#import "SpliceKitLuaInternal.h"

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

NSDictionary *SpliceKitLua_callHandler(NSDictionary *(^handler)(void)) {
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
SK_LUA_BRIDGE(static, sk_timeline_action) {
    NSDictionary *params = @{@"action": SpliceKitLua_checkString(L, 1)};
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(params);
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

// --- Playback Actions ---
SK_LUA_BRIDGE(static, sk_playback_action) {
    NSDictionary *params = @{@"action": SpliceKitLua_checkString(L, 1)};
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handlePlayback(params);
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

// --- Convenience Wrappers ---
SK_LUA_BRIDGE(static, sk_blade) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(@{@"action": @"blade"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

SK_LUA_BRIDGE(static, sk_undo) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(@{@"action": @"undo"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

SK_LUA_BRIDGE(static, sk_redo) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(@{@"action": @"redo"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

SK_LUA_BRIDGE(static, sk_play) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handlePlayback(@{@"action": @"playPause"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

SK_LUA_BRIDGE(static, sk_go_to_start) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handlePlayback(@{@"action": @"goToStart"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

SK_LUA_BRIDGE(static, sk_go_to_end) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handlePlayback(@{@"action": @"goToEnd"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

static int sk_step_frames(lua_State *L, NSString *action) {
    int count = (int)SpliceKitLua_optInteger(L, 1, 1);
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

SK_LUA_BRIDGE(static, sk_next_frame) {
    return sk_step_frames(L, @"nextFrame");
}

SK_LUA_BRIDGE(static, sk_prev_frame) {
    return sk_step_frames(L, @"prevFrame");
}

SK_LUA_BRIDGE(static, sk_seek) {
    NSMutableDictionary *params = [NSMutableDictionary dictionary];
    if (lua_isnumber(L, 1)) {
        params[@"seconds"] = @(lua_tonumber(L, 1));
    } else {
        params[@"timecode"] = SpliceKitLua_checkString(L, 1);
    }
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handlePlaybackSeek(params);
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

SK_LUA_BRIDGE(static, sk_select_clip) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(@{@"action": @"selectClipAtPlayhead"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

SK_LUA_BRIDGE(static, sk_add_marker) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(@{@"action": @"addMarker"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

SK_LUA_BRIDGE(static, sk_color_board) {
    NSDictionary *result = SpliceKitLua_callHandler(^{
        return SpliceKit_handleTimelineAction(@{@"action": @"addColorBoard"});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

// --- State Queries ---
SK_LUA_BRIDGE(static, sk_clips) {
    // Return the detailed state with full item list — this is what scripts need
    // to iterate over clips, get durations, positions, etc.
    NSDictionary *result = SpliceKitLua_callUIHandler(NO, ^{
        return SpliceKit_handleTimelineGetDetailedState(@{});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

SK_LUA_BRIDGE(static, sk_position) {
    NSDictionary *result = SpliceKitLua_callUIHandler(NO, ^{
        return SpliceKit_handlePlaybackGetPosition(@{});
    });
    SpliceKitLua_pushValue(L, result);
    return 1;
}

SK_LUA_BRIDGE(static, sk_selected) {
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
static int SpliceKitLua_pushResponse(lua_State *L, NSString *method, NSDictionary *params) {
    NSDictionary *response = SpliceKitLua_request(@{@"method": method, @"params": params});
    SpliceKitLua_pushValue(L, response[@"result"] ?: response);
    return 1;
}

static int sk_import_url_with_method(lua_State *L, NSString *method) {
    NSMutableDictionary *params = [NSMutableDictionary dictionaryWithObject:SpliceKitLua_checkString(L, 1) forKey:@"url"];
    NSDictionary *options = SpliceKitLua_toNSDictionary(L, 2);
    if (options) [params addEntriesFromDictionary:options];
    return SpliceKitLua_pushResponse(L, method, params);
}

SK_LUA_BRIDGE(static, sk_import_url) {
    return sk_import_url_with_method(L, @"urlImport.import");
}

SK_LUA_BRIDGE(static, sk_import_url_start) {
    return sk_import_url_with_method(L, @"urlImport.start");
}

SK_LUA_BRIDGE(static, sk_import_url_status) {
    return SpliceKitLua_pushResponse(L, @"urlImport.status", @{@"job_id": SpliceKitLua_checkString(L, 1)});
}

SK_LUA_BRIDGE(static, sk_import_url_cancel) {
    return SpliceKitLua_pushResponse(L, @"urlImport.cancel", @{@"job_id": SpliceKitLua_checkString(L, 1)});
}

// --- Generic RPC Passthrough ---

// sk.rpc("method.name", {param = value}) → calls any RPC method
SK_LUA_BRIDGE(static, sk_rpc) {
    NSString *method = SpliceKitLua_checkString(L, 1);
    NSDictionary *params = SpliceKitLua_toNSDictionary(L, 2) ?: @{};
    return SpliceKitLua_pushResponse(L, method, params);
}

// --- ObjC Bridge ---

// sk.eval("NSApp.delegate._targetLibrary.displayName")
SK_LUA_BRIDGE(static, sk_eval) {
    return SpliceKitLua_pushResponse(L, @"debug.eval", @{@"expression": SpliceKitLua_checkString(L, 1)});
}

// sk.call("FFLibraryDocument", "copyActiveLibraries")
// sk.call(handle, "methodName:", {args})
SK_LUA_BRIDGE(static, sk_call) {
    NSString *target = SpliceKitLua_checkString(L, 1);
    NSString *selector = SpliceKitLua_optString(L, 2, nil);
    NSString *targetKey = [target hasPrefix:@"obj_"] ? @"target" : @"className";
    NSMutableDictionary *params = [@{targetKey: target, @"returnHandle": @YES} mutableCopy];
    params[@"selector"] = selector;
    params[@"args"] = SpliceKitLua_toNSArray(L, 3);
    return SpliceKitLua_pushResponse(L, @"system.callMethodWithArgs", params);
}

// sk.release(handle) — release an object handle
SK_LUA_BRIDGE(static, sk_release) {
    return SpliceKitLua_pushResponse(L, @"object.release", @{@"handle": SpliceKitLua_checkString(L, 1)});
}

// sk.release_all() — release all handles
SK_LUA_BRIDGE(static, sk_release_all) {
    return SpliceKitLua_pushResponse(L, @"object.releaseAll", @{});
}

// --- Logging ---
SK_LUA_BRIDGE(static, sk_log) {
    SpliceKit_log(@"[Lua] %@", SpliceKitLua_checkString(L, 1));
    return 0;
}

// --- Sleep ---
SK_LUA_BRIDGE(static, sk_sleep) {
    double seconds = SpliceKitLua_checkNumber(L, 1);
    if (seconds > 0 && seconds < 60) {
        usleep((useconds_t)(seconds * 1000000));
    }
    return 0;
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

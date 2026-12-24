//
//  SpliceKitLuaPlugins.m
//  Registers Lua-backed RPC methods and provides plugin data and settings.
//

#import "SpliceKitLuaInternal.h"
#import "SpliceKitPluginRegistry.h"

@interface SpliceKitLuaMethod : NSObject
@property (nonatomic) int ref;
@property (nonatomic, copy) SpliceKitMethodHandler handler;
@end

@implementation SpliceKitLuaMethod
@end

// Registry references and the registrations that own them live on the Lua queue.
static NSMutableDictionary<NSString *, SpliceKitLuaMethod *> *sLuaPluginMethods;
static unsigned sPluginCallDepth;

static int SpliceKitLua_getPluginID(lua_State *L) {
    lua_pushglobaltable(L);
    lua_pushliteral(L, "_PLUGIN_ID");
    lua_rawget(L, -2);
    if (lua_isstring(L, -1)) lua_tostring(L, -1);
    return 1;
}

static NSString *SpliceKitLua_pluginID(lua_State *L) {
    SpliceKitLua_protect(L, SpliceKitLua_getPluginID, NULL, 0, 1);
    NSString *pluginID = SpliceKitLua_stringAt(L, -1);
    lua_pop(L, 1);
    return pluginID;
}

static NSString *SpliceKitLua_methodName(NSString *name, NSString *pluginID) {
    return pluginID.length ? [NSString stringWithFormat:@"%@.%@", pluginID, name] : name;
}

static int SpliceKitLua_refFunction(lua_State *L) {
    int *ref = lua_touserdata(L, 1);
    *ref = luaL_ref(L, LUA_REGISTRYINDEX);
    return 0;
}

static int SpliceKitLua_unrefFunction(lua_State *L) {
    const int *ref = lua_touserdata(L, 1);
    luaL_unref(L, LUA_REGISTRYINDEX, *ref);
    return 0;
}

static void SpliceKitLua_unref(lua_State *L, int ref) {
    SpliceKitLua_protect(L, SpliceKitLua_unrefFunction, &ref, 0, 0);
}

typedef struct {
    int ref;
    __unsafe_unretained NSDictionary *params;
    NSDictionary *__strong *result;
} SpliceKitLuaInvocation;

SK_LUA_BRIDGE(static, SpliceKitLua_invokePlugin) {
    SpliceKitLuaInvocation *call = lua_touserdata(L, 1);
    SpliceKitLua_checkStack(L, 2);
    lua_rawgeti(L, LUA_REGISTRYINDEX, call->ref);
    if (!lua_isfunction(L, -1)) {
        *call->result = @{@"error": @"Lua plugin handler is no longer valid"};
        return 0;
    }
    SpliceKitLua_pushValue(L, call->params);
    if (lua_pcall(L, 1, 1, 0) != LUA_OK) {
        *call->result = @{@"error": SpliceKitLua_errorAtTop(L, @"unknown Lua error")};
    } else if (lua_istable(L, -1)) {
        *call->result = SpliceKitLua_toNSDictionary(L, -1);
    } else if (lua_isstring(L, -1)) {
        // lua_isstring also matched numbers in the original plugin RPC API.
        *call->result = @{@"result": SpliceKitLua_checkString(L, lua_gettop(L))};
    } else if (lua_isboolean(L, -1)) {
        *call->result = @{@"result": @(lua_toboolean(L, -1))};
    } else {
        *call->result = @{@"status": @"ok"};
    }
    return 0;
}

static NSDictionary *SpliceKitLua_dispatchPlugin(NSString *method, SpliceKitLuaMethod *registration, NSDictionary *params) {
    __block NSDictionary *result;
    @try {
        SpliceKitLua_runRPCOnQueue(^{
            lua_State *L = SpliceKitLua_activeState();
            if (!sLuaState || !registration || sLuaPluginMethods[method] != registration) {
                result = @{@"error": [NSString stringWithFormat:@"Lua plugin method '%@' is no longer registered", method]};
                return;
            }
            if (sPluginCallDepth >= 16) {
                result = @{@"error": @"Lua plugin recursion limit exceeded"};
                return;
            }
            int top = lua_gettop(L);
            uint64_t previous = SpliceKitLua_beginExecution();
            sPluginCallDepth++;
            @try {
                NSDictionary *response;
                __attribute__((objc_precise_lifetime)) NSDictionary *arguments = params ?: @{};
                SpliceKitLuaInvocation call = {registration.ref, arguments, &response};
                SpliceKitLua_protect(L, SpliceKitLua_invokePlugin, &call, 0, 0);
                result = response;
            } @finally {
                lua_settop(L, top);
                sPluginCallDepth--;
                SpliceKitLua_endExecution(previous);
            }
        });
    } @catch (NSException *exception) {
        return @{@"error": exception.reason ?: exception.name};
    }
    return result;
}

// sk.register("methodName", handler_function, optional_metadata_table)
SK_LUA_BRIDGE(, sk_register_method) {
    NSString *name = SpliceKitLua_checkString(L, 1);
    if (!sLuaState || !name.length || !lua_isfunction(L, 2)) {
        [NSException raise:NSInvalidArgumentException format:@"sk.register needs an active VM, a method name, and a function"];
    }
    NSString *pluginID = SpliceKitLua_pluginID(L);
    NSString *method = SpliceKitLua_methodName(name, pluginID);
    NSDictionary *metadata = SpliceKitLua_toNSDictionary(L, 3);
    NSMutableDictionary *enriched = metadata ? [metadata mutableCopy] : [NSMutableDictionary dictionary];
    enriched[@"pluginId"] = pluginID;
    enriched[@"shortName"] = name;
    if (!sLuaPluginMethods) sLuaPluginMethods = [NSMutableDictionary dictionary];

    SpliceKitLuaMethod *registration = [SpliceKitLuaMethod new];
    __weak SpliceKitLuaMethod *weakRegistration = registration;
    registration.handler = ^NSDictionary *(NSDictionary *params) {
        return SpliceKitLua_dispatchPlugin(method, weakRegistration, params);
    };
    SpliceKitLua_checkStack(L, 1);
    lua_pushvalue(L, 2);
    int ref = LUA_NOREF;
    SpliceKitLua_protect(L, SpliceKitLua_refFunction, &ref, 1, 0);
    registration.ref = ref;
    BOOL accepted = NO;
    @try {
        SpliceKitLuaMethod *old = sLuaPluginMethods[method];
        accepted = SpliceKit_registerOwnedPluginMethod(method, registration.handler, enriched);
        if (accepted) {
            sLuaPluginMethods[method] = registration;
            if (old) SpliceKitLua_unref(L, old.ref);
        }
    } @finally {
        if (!accepted) SpliceKitLua_unref(L, ref);
    }
    lua_pushboolean(L, accepted);
    return 1;
}

// sk.unregister("methodName")
SK_LUA_BRIDGE(, sk_unregister_method) {
    NSString *method = SpliceKitLua_methodName(SpliceKitLua_checkString(L, 1), SpliceKitLua_pluginID(L));
    SpliceKitLuaMethod *registration = sLuaPluginMethods[method];
    if (registration) {
        SpliceKit_unregisterOwnedPluginMethod(method, registration.handler);
        [sLuaPluginMethods removeObjectForKey:method];
        SpliceKitLua_unref(L, registration.ref);
    }
    lua_pushboolean(L, 1);
    return 1;
}

void SpliceKitLua_unregisterMethods(void) {
    for (NSString *method in sLuaPluginMethods) {
        SpliceKit_unregisterOwnedPluginMethod(method, sLuaPluginMethods[method].handler);
    }
    [sLuaPluginMethods removeAllObjects];
}

// sk.plugin_data_path() — returns a writable data directory for the current plugin.
SK_LUA_BRIDGE(, sk_plugin_data_path) {
    NSString *pluginID = SpliceKitLua_pluginID(L);
    NSString *appSupport = [NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
    NSString *dataPath = [appSupport stringByAppendingPathComponent:
        [NSString stringWithFormat:@"SpliceKit/plugins/%@/data", pluginID.length ? pluginID : @"_default"]];
    [[NSFileManager defaultManager] createDirectoryAtPath:dataPath
                              withIntermediateDirectories:YES attributes:nil error:nil];
    SpliceKitLua_pushValue(L, dataPath);
    return 1;
}

static NSString *SpliceKitLua_configKey(lua_State *L) {
    NSString *key = SpliceKitLua_checkString(L, 1);
    NSString *pluginID = SpliceKitLua_pluginID(L);
    if (pluginID.length) return [NSString stringWithFormat:@"SpliceKitPlugin.%@.%@", pluginID, key];
    return [@"SpliceKitPlugin." stringByAppendingString:key];
}

SK_LUA_BRIDGE(, sk_get_config) {
    SpliceKitLua_pushValue(L, [[NSUserDefaults standardUserDefaults] objectForKey:SpliceKitLua_configKey(L)]);
    return 1;
}

// Only preferences need to drop the NSNull placeholders used for Lua array holes.
static id SpliceKitLua_propertyList(id value) {
    if (value == NSNull.null) return nil;
    if ([value isKindOfClass:[NSArray class]]) {
        NSArray *array = value;
        NSMutableArray *filtered = nil;
        for (NSUInteger i = 0; i < array.count; i++) {
            id item = array[i];
            id entry = SpliceKitLua_propertyList(item);
            if (!filtered && item != entry) {
                filtered = [NSMutableArray arrayWithCapacity:array.count];
                for (NSUInteger j = 0; j < i; j++) [filtered addObject:array[j]];
            }
            if (entry) [filtered addObject:entry];
        }
        return filtered ?: array;
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = value;
        NSMutableDictionary *filtered = nil;
        for (NSString *key in dict) {
            id item = dict[key];
            id entry = SpliceKitLua_propertyList(item);
            if (entry != item) {
                if (!filtered) filtered = [dict mutableCopy];
                filtered[key] = entry;
            }
        }
        return filtered ?: dict;
    }
    return value;
}

SK_LUA_BRIDGE(, sk_set_config) {
    NSString *key = SpliceKitLua_configKey(L);
    id value = SpliceKitLua_propertyList(SpliceKitLua_toObjC(L, 2));
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (value) [defaults setObject:value forKey:key];
    else [defaults removeObjectForKey:key];
    lua_pushboolean(L, 1);
    return 1;
}

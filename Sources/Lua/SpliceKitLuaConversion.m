//
//  SpliceKitLuaConversion.m
//  Converts Lua stack values to Objective-C objects and Objective-C objects to Lua values.
//

#import "SpliceKitLuaInternal.h"

// ============================================================================
#pragma mark - Type Conversions: ObjC → Lua
// ============================================================================

static void SpliceKitLua_pushNSDictionary(lua_State *L, NSDictionary *dict) {
    if (!dict) { lua_pushnil(L); return; }
    lua_createtable(L, 0, (int)dict.count);
    [dict enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
        const char *keyStr = [[key description] UTF8String];
        if (keyStr) {
            lua_pushstring(L, keyStr);
            SpliceKitLua_pushValue(L, obj);
            lua_settable(L, -3);
        }
    }];
}

static void SpliceKitLua_pushNSArray(lua_State *L, NSArray *array) {
    if (!array) { lua_pushnil(L); return; }
    lua_createtable(L, (int)array.count, 0);
    for (NSUInteger i = 0; i < array.count; i++) {
        SpliceKitLua_pushValue(L, array[i]);
        lua_rawseti(L, -2, (lua_Integer)(i + 1));
    }
}

void SpliceKitLua_pushValue(lua_State *L, id value) {
    if (!value || [value isKindOfClass:[NSNull class]]) {
        lua_pushnil(L);
    } else if ([value isKindOfClass:[NSString class]]) {
        lua_pushstring(L, [value UTF8String]);
    } else if ([value isKindOfClass:[NSNumber class]]) {
        NSNumber *num = value;
        // Check if it's a boolean
        if (strcmp([num objCType], @encode(BOOL)) == 0 ||
            strcmp([num objCType], @encode(char)) == 0) {
            lua_pushboolean(L, [num boolValue]);
        } else if (strcmp([num objCType], @encode(double)) == 0 ||
                   strcmp([num objCType], @encode(float)) == 0) {
            lua_pushnumber(L, [num doubleValue]);
        } else {
            lua_pushinteger(L, [num longLongValue]);
        }
    } else if ([value isKindOfClass:[NSDictionary class]]) {
        SpliceKitLua_pushNSDictionary(L, value);
    } else if ([value isKindOfClass:[NSArray class]]) {
        SpliceKitLua_pushNSArray(L, value);
    } else {
        lua_pushstring(L, [[value description] UTF8String]);
    }
}

// ============================================================================
#pragma mark - Type Conversions: Lua → ObjC
// ============================================================================

NSDictionary *SpliceKitLua_toNSDictionary(lua_State *L, int idx) {
    if (!lua_istable(L, idx)) return nil;
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    idx = lua_absindex(L, idx);
    lua_pushnil(L);
    while (lua_next(L, idx)) {
        id key = SpliceKitLua_toObjC(L, -2);
        id val = SpliceKitLua_toObjC(L, -1);
        if (key && val) dict[[key description]] = val;
        lua_pop(L, 1);  // pop value, keep key for next iteration
    }
    return dict;
}

NSArray *SpliceKitLua_toNSArray(lua_State *L, int idx) {
    if (!lua_istable(L, idx)) return nil;
    NSMutableArray *array = [NSMutableArray array];
    idx = lua_absindex(L, idx);
    lua_Integer len = luaL_len(L, idx);
    for (lua_Integer i = 1; i <= len; i++) {
        lua_rawgeti(L, idx, i);
        id val = SpliceKitLua_toObjC(L, -1);
        [array addObject:val ?: [NSNull null]];
        lua_pop(L, 1);
    }
    return array;
}

// Determine if a Lua table is a sequence (array) or a map (dict)
static BOOL SpliceKitLua_isSequence(lua_State *L, int idx) {
    idx = lua_absindex(L, idx);
    lua_Integer len = luaL_len(L, idx);
    if (len == 0) {
        // Empty table — check if there are any keys at all
        lua_pushnil(L);
        if (lua_next(L, idx)) {
            lua_pop(L, 2);
            return NO;  // has non-integer keys → dict
        }
        return YES;  // truly empty → array
    }
    return YES;  // has sequence part → treat as array
}

id SpliceKitLua_toObjC(lua_State *L, int idx) {
    switch (lua_type(L, idx)) {
        case LUA_TNIL:
            return [NSNull null];
        case LUA_TBOOLEAN:
            return @(lua_toboolean(L, idx));
        case LUA_TNUMBER:
            if (lua_isinteger(L, idx))
                return @(lua_tointeger(L, idx));
            return @(lua_tonumber(L, idx));
        case LUA_TSTRING:
            return @(lua_tostring(L, idx));
        case LUA_TTABLE:
            if (SpliceKitLua_isSequence(L, idx))
                return SpliceKitLua_toNSArray(L, idx);
            return SpliceKitLua_toNSDictionary(L, idx);
        default:
            return [NSString stringWithFormat:@"<%s>", luaL_typename(L, idx)];
    }
}

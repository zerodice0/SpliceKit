//
//  SpliceKitLuaConversion.m
//  Converts Lua stack values to Objective-C objects and back.
//

#import "SpliceKitLuaInternal.h"

void SpliceKitLua_checkStack(lua_State *L, int slots) {
    // lua_checkstack uses the non-raising stack growth path in Lua 5.4.
    if (!lua_checkstack(L, slots)) {
        [NSException raise:NSInternalInconsistencyException format:@"Lua stack limit exceeded"];
    }
}

int SpliceKitLua_pcall(lua_State *L, lua_CFunction function, void *context, int nargs, int nresults) {
    SpliceKitLua_checkStack(L, 2);
    int first = lua_gettop(L) - nargs + 1;
    lua_pushcfunction(L, function); // no closure allocation without upvalues
    lua_insert(L, first);
    lua_pushlightuserdata(L, context);
    lua_insert(L, first + 1);
    return lua_pcall(L, nargs + 1, nresults, 0);
}

NSString *SpliceKitLua_stringAt(lua_State *L, int index) {
    if (lua_type(L, index) != LUA_TSTRING) return nil;
    size_t length;
    const char *bytes = lua_tolstring(L, index, &length);
    // Lua strings are bytes, not necessarily UTF-8, and can include NULs.
    return [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithBytes:bytes length:length encoding:NSISOLatin1StringEncoding]
        ?: @"";
}

NSString *SpliceKitLua_errorAtTop(lua_State *L, NSString *fallback) {
    return SpliceKitLua_stringAt(L, -1) ?: fallback;
}

void SpliceKitLua_protect(lua_State *L, lua_CFunction function, void *context, int nargs, int nresults) {
    if (SpliceKitLua_pcall(L, function, context, nargs, nresults) != LUA_OK) {
        NSString *message = SpliceKitLua_errorAtTop(L, @"Lua operation failed");
        lua_pop(L, 1);
        [NSException raise:NSInvalidArgumentException format:@"%@", message];
    }
}

static _Thread_local lua_State *sBridgeState;

lua_State *SpliceKitLua_activeState(void) {
    return sBridgeState ?: sLuaState;
}

int SpliceKitLua_bridge(lua_State *L, lua_CFunction function) {
    char error[1024] = "Objective-C bridge operation failed";
    lua_State *previous = sBridgeState;
    sBridgeState = L;
    @try {
        return function(L);
    } @catch (id exception) {
        @try {
            NSException *native = [exception isKindOfClass:[NSException class]] ? exception : nil;
            const char *message = (native.reason ?: native.name).UTF8String;
            if (message && *message) snprintf(error, sizeof(error), "%s", message);
        } @catch (id reportingException) {
            (void)reportingException;
        }
    } @finally {
        sBridgeState = previous;
    }
    // Calling luaL_error from the catch would skip ARC and exception cleanup.
    return luaL_error(L, "%s", error);
}

static int SpliceKitLua_coerceString(lua_State *L) {
    luaL_checkstring(L, 2);
    return 1;
}

NSString *SpliceKitLua_checkString(lua_State *L, int index) {
    if (lua_type(L, index) == LUA_TNUMBER) {
        index = lua_absindex(L, index);
        SpliceKitLua_checkStack(L, 1);
        lua_pushvalue(L, index);
        SpliceKitLua_protect(L, SpliceKitLua_coerceString, NULL, 1, 1);
        lua_replace(L, index);
    }
    NSString *string = SpliceKitLua_stringAt(L, index);
    if (!string) [NSException raise:NSInvalidArgumentException format:@"argument %d must be a string", index];
    return string;
}

NSString *SpliceKitLua_optString(lua_State *L, int index, NSString *fallback) {
    return lua_isnoneornil(L, index) ? fallback : SpliceKitLua_checkString(L, index);
}

lua_Number SpliceKitLua_checkNumber(lua_State *L, int index) {
    int isNumber;
    lua_Number number = lua_tonumberx(L, index, &isNumber);
    if (!isNumber) [NSException raise:NSInvalidArgumentException format:@"argument %d must be a number", index];
    return number;
}

lua_Integer SpliceKitLua_optInteger(lua_State *L, int index, lua_Integer fallback) {
    if (lua_isnoneornil(L, index)) return fallback;
    int isInteger;
    lua_Integer number = lua_tointegerx(L, index, &isInteger);
    if (!isInteger) [NSException raise:NSInvalidArgumentException format:@"argument %d must be an integer", index];
    return number;
}

static const unsigned kMaxTableDepth = 64;

static void SpliceKitLua_checkDepth(unsigned depth) {
    if (depth == kMaxTableDepth) {
        [NSException raise:NSInvalidArgumentException format:@"Lua conversion exceeded the nesting limit (cyclic or deeply nested value)"];
    }
}

typedef struct { const char *bytes; size_t length; } SpliceKitLuaString;

// Allocating Lua operations run in C thunks, never across live ObjC locals.
static int SpliceKitLua_pushString(lua_State *L) {
    const SpliceKitLuaString *string = lua_touserdata(L, 1);
    lua_pushlstring(L, string->bytes, string->length);
    return 1;
}

static int SpliceKitLua_createTable(lua_State *L) {
    const int *sizes = lua_touserdata(L, 1);
    lua_createtable(L, sizes[0], sizes[1]);
    return 1;
}

static int SpliceKitLua_setEntry(lua_State *L) {
    lua_rawset(L, 2);
    return 0;
}

static int SpliceKitLua_setElement(lua_State *L) {
    const lua_Integer *index = lua_touserdata(L, 1);
    lua_rawseti(L, 2, *index);
    return 0;
}

static void SpliceKitLua_pushObject(lua_State *L, id value, unsigned depth) {
    SpliceKitLua_checkStack(L, 3);
    if (!value || value == NSNull.null) {
        lua_pushnil(L);
    } else if ([value isKindOfClass:[NSNumber class]]) {
        NSNumber *num = value;
        const char *type = num.objCType;
        if (strcmp(type, @encode(BOOL)) == 0 || strcmp(type, @encode(char)) == 0) {
            lua_pushboolean(L, num.boolValue);
        } else if (strcmp(type, @encode(double)) == 0 || strcmp(type, @encode(float)) == 0) {
            lua_pushnumber(L, num.doubleValue);
        } else {
            lua_pushinteger(L, num.longLongValue);
        }
    } else if ([value isKindOfClass:[NSDictionary class]]) {
        SpliceKitLua_checkDepth(depth);
        NSDictionary *dict = value;
        int sizes[] = {0, (int)MIN(dict.count, INT_MAX)};
        SpliceKitLua_protect(L, SpliceKitLua_createTable, sizes, 0, 1);
        for (id key in dict) {
            lua_pushvalue(L, -1);
            SpliceKitLua_pushObject(L, [key description], depth + 1);
            SpliceKitLua_pushObject(L, dict[key], depth + 1);
            SpliceKitLua_protect(L, SpliceKitLua_setEntry, NULL, 3, 0);
        }
    } else if ([value isKindOfClass:[NSArray class]]) {
        SpliceKitLua_checkDepth(depth);
        NSArray *array = value;
        int sizes[] = {(int)MIN(array.count, INT_MAX), 0};
        SpliceKitLua_protect(L, SpliceKitLua_createTable, sizes, 0, 1);
        lua_Integer index = 1;
        for (id item in array) {
            lua_pushvalue(L, -1);
            SpliceKitLua_pushObject(L, item, depth + 1);
            SpliceKitLua_protect(L, SpliceKitLua_setElement, &index, 2, 0);
            index++;
        }
    } else {
        __attribute__((objc_precise_lifetime)) NSString *text = [value isKindOfClass:[NSString class]] ? value : [value description];
        const char *bytes = text.UTF8String;
        SpliceKitLuaString string = {
            bytes, bytes ? [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] : 0
        };
        if (bytes) SpliceKitLua_protect(L, SpliceKitLua_pushString, &string, 0, 1);
        else lua_pushnil(L);
    }
}

void SpliceKitLua_pushValue(lua_State *L, id value) {
    SpliceKitLua_pushObject(L, value, 0);
}

static id SpliceKitLua_readObject(lua_State *L, int idx, unsigned depth);

static NSDictionary *SpliceKitLua_readDictionary(lua_State *L, int idx, unsigned depth) {
    SpliceKitLua_checkDepth(depth);
    SpliceKitLua_checkStack(L, 2);
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    idx = lua_absindex(L, idx);
    lua_pushnil(L);
    while (lua_next(L, idx)) {
        // Reading the key must not coerce it on the Lua stack.
        id key = SpliceKitLua_readObject(L, -2, depth + 1);
        id value = SpliceKitLua_readObject(L, -1, depth + 1);
        dict[[key description]] = value;
        lua_pop(L, 1);
    }
    return dict;
}

static NSArray *SpliceKitLua_readArray(lua_State *L, int idx, unsigned depth) {
    SpliceKitLua_checkDepth(depth);
    SpliceKitLua_checkStack(L, 1);
    NSMutableArray *array = [NSMutableArray array];
    idx = lua_absindex(L, idx);
    lua_Unsigned len = lua_rawlen(L, idx);
    for (lua_Unsigned i = 1; i <= len; i++) {
        lua_rawgeti(L, idx, (lua_Integer)i);
        [array addObject:SpliceKitLua_readObject(L, -1, depth + 1)];
        lua_pop(L, 1);
    }
    return array;
}

static id SpliceKitLua_readObject(lua_State *L, int idx, unsigned depth) {
    switch (lua_type(L, idx)) {
        case LUA_TNONE:
        case LUA_TNIL:
            return NSNull.null;
        case LUA_TBOOLEAN:
            return @(lua_toboolean(L, idx));
        case LUA_TNUMBER:
            if (lua_isinteger(L, idx)) return @(lua_tointeger(L, idx));
            return @(lua_tonumber(L, idx));
        case LUA_TSTRING:
            return SpliceKitLua_stringAt(L, idx);
        case LUA_TTABLE:
            if (lua_rawlen(L, idx) != 0) return SpliceKitLua_readArray(L, idx, depth);
            idx = lua_absindex(L, idx);
            SpliceKitLua_checkStack(L, 2);
            lua_pushnil(L);
            if (!lua_next(L, idx)) return @[];
            lua_pop(L, 2);
            return SpliceKitLua_readDictionary(L, idx, depth);
        default:
            return [NSString stringWithFormat:@"<%s>", luaL_typename(L, idx)];
    }
}

NSDictionary *SpliceKitLua_toNSDictionary(lua_State *L, int idx) {
    return lua_istable(L, idx) ? SpliceKitLua_readDictionary(L, idx, 0) : nil;
}

NSArray *SpliceKitLua_toNSArray(lua_State *L, int idx) {
    return lua_istable(L, idx) ? SpliceKitLua_readArray(L, idx, 0) : nil;
}

id SpliceKitLua_toObjC(lua_State *L, int idx) {
    return SpliceKitLua_readObject(L, idx, 0);
}

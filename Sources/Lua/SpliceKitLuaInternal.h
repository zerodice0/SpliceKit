//
//  SpliceKitLuaInternal.h
//  Private state and declarations shared by the embedded Lua runtime and its bridge.
//

#ifndef SpliceKitLuaInternal_h
#define SpliceKitLuaInternal_h

#import "SpliceKitLua.h"
#import "SpliceKit.h"
#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#include "lua.h"
#include "lualib.h"
#include "lauxlib.h"

#pragma GCC visibility push(hidden)

// SpliceKitLua.m
extern lua_State *sLuaState;
extern NSDate *sExecutionStartTime;
extern NSString *sScriptsDir;
void SpliceKitLua_timeoutHook(lua_State *L, lua_Debug *ar);
void SpliceKitLua_runRPCOnQueue(dispatch_block_t work);

// SpliceKitLuaConversion.m
void SpliceKitLua_pushValue(lua_State *L, id value);
NSDictionary *SpliceKitLua_toNSDictionary(lua_State *L, int idx);
NSArray *SpliceKitLua_toNSArray(lua_State *L, int idx);
id SpliceKitLua_toObjC(lua_State *L, int idx);

// SpliceKitLuaModule.m
void SpliceKitLua_registerSkModule(lua_State *L);

// SpliceKitLuaUI.m
int sk_alert(lua_State *L);
int sk_toast(lua_State *L);
int sk_prompt(lua_State *L);

// SpliceKitLuaPlugins.m
int sk_register_method(lua_State *L);
int sk_unregister_method(lua_State *L);
int sk_plugin_data_path(lua_State *L);
int sk_get_config(lua_State *L);
int sk_set_config(lua_State *L);

// SpliceKitLuaWatcher.m
extern NSMutableSet<NSString *> *sWatchedPaths;
extern NSMutableDictionary<NSString *, NSTimer *> *sDebounceTimers;
void SpliceKitLua_startFileWatcher(void);

#pragma GCC visibility pop

#endif

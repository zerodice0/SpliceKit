//
//  SpliceKitLuaInternal.h
//  Private state and declarations shared by the embedded Lua runtime and its bridge.
//

#ifndef SpliceKitLuaInternal_h
#define SpliceKitLuaInternal_h

#import "SpliceKitLua.h"
#import "SpliceKitLuaPanel.h"
#import "SpliceKit.h"
#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#include "lua.h"
#include "lualib.h"
#include "lauxlib.h"

#pragma GCC visibility push(hidden)

// SpliceKitLua.m
extern lua_State *sLuaState; // Lua queue only
extern NSString *sScriptsDir;
void SpliceKitLua_runRPCOnQueue(dispatch_block_t work);
BOOL SpliceKitLua_onQueue(void);
lua_State *SpliceKitLua_activeState(void);
NSDictionary *SpliceKitLua_resetResult(void);
BOOL SpliceKitLua_isComplete(NSString *code);
NSDictionary *SpliceKitLua_executePluginFile(NSString *path, NSString *pluginId, NSString *libPath);
void SpliceKitLua_runAutoScripts(void);
uint64_t SpliceKitLua_beginExecution(void);
void SpliceKitLua_endExecution(uint64_t previousDeadline);

// SpliceKitLuaConversion.m
int SpliceKitLua_pcall(lua_State *L, lua_CFunction function, void *context, int nargs, int nresults);
void SpliceKitLua_protect(lua_State *L, lua_CFunction function, void *context, int nargs, int nresults);
int SpliceKitLua_bridge(lua_State *L, lua_CFunction function);
NSString *SpliceKitLua_stringAt(lua_State *L, int index);
NSString *SpliceKitLua_errorAtTop(lua_State *L, NSString *fallback);
NSString *SpliceKitLua_checkString(lua_State *L, int index);
NSString *SpliceKitLua_optString(lua_State *L, int index, NSString *fallback);
lua_Number SpliceKitLua_checkNumber(lua_State *L, int index);
lua_Integer SpliceKitLua_optInteger(lua_State *L, int index, lua_Integer fallback);
void SpliceKitLua_checkStack(lua_State *L, int slots);
void SpliceKitLua_pushValue(lua_State *L, id value);
NSDictionary *SpliceKitLua_toNSDictionary(lua_State *L, int idx);
NSArray *SpliceKitLua_toNSArray(lua_State *L, int idx);
id SpliceKitLua_toObjC(lua_State *L, int idx);

#define SK_LUA_BRIDGE(linkage, name) \
    static int name##_body(lua_State *L); \
    linkage int name(lua_State *L) { return SpliceKitLua_bridge(L, name##_body); } \
    static int name##_body(lua_State *L)

// SpliceKitLuaModule.m
void SpliceKitLua_registerSkModule(lua_State *L);

// SpliceKitLuaUI.m
int sk_alert(lua_State *L);
int sk_toast(lua_State *L);
int sk_prompt(lua_State *L);

// SpliceKitLuaPlugins.m
void SpliceKitLua_unregisterMethods(void);
int sk_register_method(lua_State *L);
int sk_unregister_method(lua_State *L);
int sk_plugin_data_path(lua_State *L);
int sk_get_config(lua_State *L);
int sk_set_config(lua_State *L);

// SpliceKitLuaWatcher.m
void SpliceKitLua_initializeWatcher(void);

#pragma GCC visibility pop

// ============================================================================
#pragma mark - Extern Declarations (handlers in Sources/Server)
// ============================================================================

// Non-static handlers we call directly for hot-path operations
extern NSDictionary *SpliceKit_handleTimelineAction(NSDictionary *params);

extern NSDictionary *SpliceKit_handlePlayback(NSDictionary *params);

#pragma GCC visibility push(hidden)

// SpliceKitLuaModule.m
NSDictionary *SpliceKitLua_callHandler(NSDictionary *(^handler)(void));

// SpliceKitLuaModuleActions.m
int sk_index(lua_State *L);

#pragma GCC visibility pop

// ============================================================================
#pragma mark - Input Field (handles Up/Down for history)
// ============================================================================
@class SpliceKitLuaPanel;

@interface SpliceKitLuaInputField : NSTextField
@property (nonatomic, weak) SpliceKitLuaPanel *luaPanel;
@end

// ============================================================================
#pragma mark - Panel
// ============================================================================
@interface SpliceKitLuaPanel () <NSWindowDelegate, NSTextFieldDelegate>
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) NSTextView *outputView;
@property (nonatomic, strong) SpliceKitLuaInputField *inputField;
@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) NSMutableArray<NSString *> *history;
@property (nonatomic) NSInteger historyIndex;
@property (nonatomic, copy) NSString *pendingInput;  // saved when browsing history
@property (nonatomic, strong) NSMutableString *multilineBuffer;
@property (nonatomic) NSUInteger outputLineCount;
- (void)inputSubmitted:(id)sender;
- (void)runFileClicked:(id)sender;
- (void)resetClicked:(id)sender;
- (void)clearClicked:(id)sender;
@end

@interface SpliceKitLuaPanel (Layout)
- (void)setupPanelIfNeeded;
@end

#pragma GCC visibility push(hidden)

// SpliceKitLuaPanel.m
NSFont *SpliceKitLuaPanel_monoFont(CGFloat size);

#pragma GCC visibility pop

#endif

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

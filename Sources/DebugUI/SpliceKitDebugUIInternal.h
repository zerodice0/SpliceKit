//
//  SpliceKitDebugUIInternal.h
//  Private controller and helpers shared by the Debug preferences pane and menu.
//

#ifndef SpliceKitDebugUIInternal_h
#define SpliceKitDebugUIInternal_h

#import "SpliceKitDebugUI.h"
#import "SpliceKit.h"
#import "SpliceKitLogPanel.h"
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - Controller (owns targets for all actions)
@interface SpliceKitDebugController : NSObject <NSMenuDelegate>
+ (instancetype)shared;
@property (nonatomic, weak) NSMenuItem *debugMenuItem;  // the top-level bar item
@property (nonatomic, strong) id debugPrefsModule;      // PEAppDebugPreferencesModule instance
@property (nonatomic, strong) NSView *debugPrefsView;   // our programmatic view

- (void)toggleBoolDefault:(id)sender;
- (void)setLogLevel:(id)sender;
- (void)setIntDefault:(id)sender;
- (void)applyPreset:(id)sender;
- (void)toggleCGContextDraw:(id)sender;
- (void)toggleSaveSearchResults:(id)sender;
- (void)toggleSaveTranscription:(id)sender;
- (void)startFramerateMonitor:(id)sender;
- (void)stopFramerateMonitor:(id)sender;
- (void)clearAllDebugFlags:(id)sender;
@end

#pragma GCC visibility push(hidden)

// SpliceKitDebugUI.m
NSArray<NSString *> *SKDebug_tlkVisualFlags(void);
NSArray<NSString *> *SKDebug_tlkLoggingFlags(void);
NSArray<NSString *> *SKDebug_renderFlags(void);
NSArray<NSString *> *SKDebug_fcpBehaviorFlags(void);
NSArray<NSString *> *SKDebug_logLevelNames(void);
NSString *SKDebug_humanizeKey(NSString *key);

#pragma GCC visibility pop

#endif

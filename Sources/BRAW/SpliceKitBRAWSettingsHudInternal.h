//
//  SpliceKitBRAWSettingsHudInternal.h
//  Defines the HUD's shared controls and window state.
//

#ifndef SpliceKitBRAWSettingsHudInternal_h
#define SpliceKitBRAWSettingsHudInternal_h

#import "SpliceKitBRAWSettingsHud.h"
#import "SpliceKitBRAWAdjustmentInfo.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <CoreMedia/CoreMedia.h>

// Host-side BRAW entry points (defined in Sources/BRAW). Declared here so
// we don't need a header change in SpliceKit.h.
extern "C" {
void SpliceKitBRAW_SetRAWSettingsForPath(CFStringRef _Nonnull pathRef, CFDictionaryRef _Nullable settingsRef);
CFDictionaryRef _Nullable SpliceKitBRAW_CopyRAWSettingsForPath(CFStringRef _Nonnull pathRef);
}

NS_ASSUME_NONNULL_BEGIN

#pragma mark - Descriptors

// Control kinds supported in the HUD grid.
typedef NS_ENUM(NSInteger, SpliceKitBRAWControlKind) {
    SpliceKitBRAWControlKindSlider,        // NSSlider, float/int
    SpliceKitBRAWControlKindPopupNumeric,  // NSPopUpButton, NSNumber values
    SpliceKitBRAWControlKindPopupString,   // NSPopUpButton, NSString values
    SpliceKitBRAWControlKindCheckbox,      // NSButton, BOOL backing
    SpliceKitBRAWControlKindSection,       // section header, no control
};

@interface SpliceKitBRAWControlDescriptor : NSObject
@property (nonatomic, copy)   NSString *key;             // BRAW settings key
@property (nonatomic, copy)   NSString *label;
@property (nonatomic, assign) SpliceKitBRAWControlKind kind;
@property (nonatomic, assign) double minValue;
@property (nonatomic, assign) double maxValue;
@property (nonatomic, assign) double defaultValue;       // numeric default
@property (nonatomic, copy, nullable) NSString *defaultString;
@property (nonatomic, copy, nullable) NSArray<NSNumber *> *popupValues;
@property (nonatomic, copy, nullable) NSArray<NSString *> *popupStrings;
@property (nonatomic, copy, nullable) NSString *format;  // printf-style readout
@end

#pragma mark - HUD implementation
@interface SpliceKitBRAWSettingsHud () <NSWindowDelegate> {
    // Backing storage of properties that the categories read directly.
    NSPanel *_Nullable _panel;
    NSMutableDictionary<NSString *, id> *_controlByKey;
    NSString *_Nullable _currentPath;
    NSGridView *_Nullable _grid;
    NSMutableDictionary<NSString *, NSTextField *> *_readoutByKey;
    NSMutableDictionary<NSString *, NSButton *> *_revertButtonByKey;
    SpliceKitBRAWAdjustmentInfo *_adjustmentInfo;
    BOOL _suppressActions;
    __weak id _Nullable _currentAsset;
}
@property (nonatomic, strong, nullable) NSPanel *panel;
@property (nonatomic, strong, nullable) NSGridView *grid;
@property (nonatomic, strong, nullable) NSTextField *itemLabel;
@property (nonatomic, strong, nullable) NSTextField *subtitleLabel;
@property (nonatomic, strong, nullable) NSBox *formBox;
@property (nonatomic, weak, nullable) id currentAsset;
@property (nonatomic, weak, nullable) id currentLibrary;
@property (nonatomic) NSUInteger persistGeneration;
@property (nonatomic) BOOL persistPending;
@property (nonatomic) NSUInteger persistRetriesRemaining;
@property (nonatomic, strong) NSHashTable *closingLibraries;
@property (nonatomic, copy, nullable) NSString *currentPath;
@property (nonatomic, strong) SpliceKitBRAWAdjustmentInfo *adjustmentInfo;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *controlByKey;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSTextField *> *readoutByKey;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSButton *> *revertButtonByKey;
@property (nonatomic, assign) BOOL suppressActions;

- (instancetype)init;
- (void)reloadAdjustmentInfoFromAsset;
@end

@interface SpliceKitBRAWSettingsHud (Controls)
- (void)ensurePanel;
- (void)rebuildControls;
@end

@interface SpliceKitBRAWSettingsHud (Edits)
- (void)refreshControlValues;
- (void)sliderChanged:(NSSlider *)sender;
- (void)popupChanged:(NSPopUpButton *)sender;
- (void)checkboxChanged:(NSButton *)sender;
- (void)revertFieldPressed:(NSButton *)sender;
- (void)persistAssetSettingsNow;
- (void)schedulePersistAssetWrite;
- (void)writeSettingsToAssetAndCache;
- (void)updateDecoderSettingsCache;
@end

#pragma GCC visibility push(hidden)

// SpliceKitBRAWSettingsHudControls.mm
NSArray<SpliceKitBRAWControlDescriptor *> *SpliceKitBRAWBuildDescriptors(void);

#pragma GCC visibility pop

NS_ASSUME_NONNULL_END

#endif

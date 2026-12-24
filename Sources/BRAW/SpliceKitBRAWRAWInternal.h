//
//  SpliceKitBRAWRAWInternal.h
//  Declares helpers shared by the inspector hooks and tile injection.
//

#ifndef SpliceKitBRAWRAWInternal_h
#define SpliceKitBRAWRAWInternal_h

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreMedia/CoreMedia.h>
#import "SpliceKitBRAWAdjustmentInfo.h"
#import "SpliceKitBRAWInspectorTile.h"
#import "SpliceKitBRAWToolboxCheck.h"

// SpliceKit_registerPluginMethod lives in SpliceKitPluginRegistry.m (plain ObjC, C
// linkage). Since we're .mm and build with -undefined dynamic_lookup, we must
// explicitly request C linkage or the runtime loader looks for a C++-mangled
// symbol that doesn't exist and we crash on first call.
extern "C" {

typedef NSDictionary *(^SpliceKitMethodHandler)(NSDictionary *params);

void SpliceKit_registerPluginMethod(NSString *method,
                                    SpliceKitMethodHandler handler,
                                    NSDictionary *metadata);

void SpliceKitBRAW_SetRAWSettingsForPath(CFStringRef pathRef, CFDictionaryRef settingsRef);

id SpliceKit_getActiveTimelineModule(void);

}

#pragma GCC visibility push(hidden)

// SpliceKitBRAWRAWAssets.mm
void SpliceKitBRAWRAWTrace(NSString *message);
BOOL SpliceKitBRAWRAWHasBRAWCodec(id obj);
NSString *SpliceKitBRAWRAWNormalizedMediaPathFromObject(id root);
NSDictionary *SpliceKitBRAWRAWSettingsDictFromRAWAdjustmentInfo(id rawAdjustmentInfo);
BOOL SpliceKitBRAWRAWAnyItemIsBRAW(id items);

// SpliceKitBRAWRAWTiles.mm
void SpliceKitBRAWRAWRegisterInspectorRPCs(void);

#pragma GCC visibility pop

#endif

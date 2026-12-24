//
//  SpliceKitEffectBrowserUIInternal.h
//  Runtime lookup and adjustment clip helpers for the effect browser hooks.
//

#ifndef SpliceKitEffectBrowserUIInternal_h
#define SpliceKitEffectBrowserUIInternal_h

#import "SpliceKitServerInternal.h"

#pragma GCC visibility push(hidden)

// SpliceKitEffectBrowserUIAdjustmentClip.m
Class SpliceKit_findLoadedClassNamed(const char *wantedName);
void SpliceKit_effectDragExtractEffectInfo(
    id pasteboard, id timelineModule, NSString **outEffectID, NSString **outEffectName);

#pragma GCC visibility pop

#endif

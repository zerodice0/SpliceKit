//
//  SpliceKitFreezeExtendInternal.h
//  Private state and entry points for freeze-frame transitions.
//

#ifndef SpliceKitFreezeExtendInternal_h
#define SpliceKitFreezeExtendInternal_h

#import "SpliceKitServerInternal.h"

#pragma GCC visibility push(hidden)
extern IMP sOrigDisplayTransitionAlert;
extern BOOL sFreezeExtendForceOverlap;
extern double sFreezeExtendTargetClipStart;
void SpliceKit_beginFreezeExtend(id sequence);
BOOL SpliceKit_isFreezeExtendSequence(id sequence);
double SpliceKit_transitionTargetStart(id objects, id context);
char SpliceKit_swizzled_displayTransitionAlert(id self, SEL cmd, char *result);
#pragma GCC visibility pop

#endif

//
//  SpliceKitFreezeExtendInternal.h
//  Private state and entry points for freeze-frame transitions.
//

#ifndef SpliceKitFreezeExtendInternal_h
#define SpliceKitFreezeExtendInternal_h

#import "SpliceKitServerInternal.h"

#pragma GCC visibility push(hidden)

// SpliceKitFreezeExtend.m
extern BOOL sForceOverlap;
extern IMP sOrigActionAddTransitions;
extern IMP sOrigOperationAddTransitionsAskedRetry;
extern IMP sOrigDisplayTransitionAlert;

// SpliceKitFreezeExtendReplay.m
extern double sFreezeExtendTargetClipStart;
extern double sFreezeExtendTargetClipEnd;
extern CMTime sFreezeExtendOperationDuration;
extern BOOL sFreezeExtendHasOperationReplay;
void SpliceKit_transitionCaptureTargetFromObjects(id objects, id context, NSString *source);
void SpliceKit_captureTransitionReplayRequest(id sequence, id spineObjects,
    BOOL before, BOOL after, id effects,
    id rootItem, BOOL reportErrors,
    NSString *source);
void SpliceKit_captureOperationTransitionReplayRequest(
    id sequence, id spineObject, id spineObjectsToAddTransition, BOOL before, BOOL after,
    id effects, CMTime transitionDuration, id spareTransition, int reportErrors,
    NSString *source);
BOOL SpliceKit_replayCapturedTransitionRequest(id timeline, NSString **outReason);
BOOL SpliceKit_replayCapturedOperationTransitionRequest(id timeline, NSString **outReason);

// SpliceKitFreezeExtendRepair.m
BOOL SpliceKit_failFreezeExtendRepair(NSString **outReason, NSString *reason);
BOOL SpliceKit_attemptFreezeExtendRepairRightSide(NSString **outReason);

// SpliceKitFreezeExtendHold.m
char SpliceKit_swizzled_displayTransitionAlert(id self, SEL _cmd, char *result);

#pragma GCC visibility pop

#endif

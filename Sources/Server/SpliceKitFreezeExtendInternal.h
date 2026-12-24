//
//  SpliceKitFreezeExtendInternal.h
//  Private state and entry points for freeze-frame transitions.
//

#ifndef SpliceKitFreezeExtendInternal_h
#define SpliceKitFreezeExtendInternal_h

#import "SpliceKitServerInternal.h"

#pragma GCC visibility push(hidden)
// While active, transitions added to `sequence` get missing media from freeze frames.
void SpliceKit_beginFreezeExtend(id sequence);
void SpliceKit_endFreezeExtend(void);
extern BOOL sFreezeExtendDidApply;
extern NSString *sFreezeExtendFailure;

// Adds freeze frames beyond the edges a transition of `duration` will use.
// Runs inside the open edit that adds the transition. Returns NO after a failed change.
BOOL SpliceKit_addFreezeFrameHandles(id sequence, id objects, BOOL before, BOOL after,
                                     CMTime duration, BOOL *extended, NSError **error);
#pragma GCC visibility pop

#endif

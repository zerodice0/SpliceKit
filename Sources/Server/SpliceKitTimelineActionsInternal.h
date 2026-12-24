//
//  SpliceKitTimelineActionsInternal.h
//  Private dispatch helpers for timeline actions.
//

#ifndef SpliceKitTimelineActionsInternal_h
#define SpliceKitTimelineActionsInternal_h

#import "SpliceKitServerInternal.h"

#pragma GCC visibility push(hidden)
NSDictionary *SpliceKit_timelineActionMap(void);
BOOL SpliceKit_tryTimelineHistoryAction(NSString *action, NSDictionary *__strong *result);
BOOL SpliceKit_tryTimelineTransitionAction(NSString *action, NSDictionary *__strong *result);
BOOL SpliceKit_tryTimelineKeyframeAction(NSString *action, NSDictionary *__strong *result);
BOOL SpliceKit_tryTimelineAudioAction(NSString *action, NSDictionary *__strong *result);
#pragma GCC visibility pop

#endif

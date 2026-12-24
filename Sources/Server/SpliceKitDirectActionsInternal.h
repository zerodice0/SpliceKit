//
//  SpliceKitDirectActionsInternal.h
//  Private context and topic handlers for direct timeline actions.
//

#ifndef SpliceKitDirectActionsInternal_h
#define SpliceKitDirectActionsInternal_h

#import "SpliceKitServerInternal.h"

typedef struct {
    NSDictionary *params;
    NSString *action;
    id timeline;
    id sequence;
    id rootItem;
    id (^getSelectedItems)(void);
} SpliceKitDirectActionContext;

#pragma GCC visibility push(hidden)
BOOL SpliceKit_tryDirectMarkerAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result);
BOOL SpliceKit_tryDirectRetimeAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result);
BOOL SpliceKit_tryDirectTrimAndNudgeAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result);
BOOL SpliceKit_tryDirectAudioAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result);
BOOL SpliceKit_tryDirectMulticamAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result);
BOOL SpliceKit_tryDirectKeywordAndRoleAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result);
BOOL SpliceKit_tryDirectEffectAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result);
BOOL SpliceKit_tryDirectClipAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result);
BOOL SpliceKit_tryDirectCaptionAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result);
BOOL SpliceKit_tryDirectAuditionAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result);
BOOL SpliceKit_tryDirectAnalysisAndAlignmentAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result);
BOOL SpliceKit_tryDirectLaneAction(const SpliceKitDirectActionContext *context,
                                   NSDictionary *__strong *result);
#pragma GCC visibility pop

#endif

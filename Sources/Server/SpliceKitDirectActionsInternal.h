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
} SpliceKitDirectActionContext;

static inline id SpliceKit_directObject(id target, SEL selector) {
    return [target respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(target, selector) : nil;
}

static inline BOOL SpliceKit_directFlag(NSDictionary *params, NSString *key, BOOL fallback, BOOL *value) {
    NSNumber *number = SpliceKit_jsonNumber(params[key] ?: @(fallback));
    if (!number || (number.doubleValue != 0 && number.doubleValue != 1)) return NO;
    *value = number.boolValue;
    return YES;
}

static inline NSDictionary *SpliceKit_directResult(BOOL ok, NSError *error, NSDictionary *success) {
    return ok && !error ? success : @{@"error": error.localizedDescription ?: @"Final Cut Pro could not perform the action"};
}

static inline BOOL SpliceKit_directFailure(NSDictionary *__strong *result, NSString *message) {
    *result = @{@"error": message};
    return YES;
}

static inline BOOL SpliceKit_directUnavailable(NSDictionary *__strong *result, NSString *action, SEL selector) {
    return SpliceKit_directFailure(result, [NSString stringWithFormat:
        @"%@ (%@) is not available in this Final Cut Pro timeline", action, NSStringFromSelector(selector)]);
}

static inline NSArray *SpliceKit_directSelection(const SpliceKitDirectActionContext *context) {
    NSArray *items = SpliceKit_mixerArrayFromContainer(SpliceKit_directObject(context->timeline, @selector(selectedItems)));
    Class objectClass = objc_getClass("FFAnchoredObject");
    for (id item in items) {
        if (![item isKindOfClass:objectClass] || SpliceKit_directObject(item, @selector(sequence)) != context->sequence) return nil;
    }
    return items;
}

static inline CMTime SpliceKit_directPlayhead(const SpliceKitDirectActionContext *context) {
    SEL selector = @selector(currentSequenceTime);
    return [context->timeline respondsToSelector:selector]
        ? ((CMTime (*)(id, SEL))STRET_MSG)(context->timeline, selector) : kCMTimeInvalid;
}

static inline CMTime SpliceKit_directSeconds(id value) {
    NSNumber *number = SpliceKit_jsonNumber(value);
    return number ? CMTimeMakeWithSeconds(number.doubleValue, 60000) : kCMTimeInvalid;
}

typedef BOOL (*SpliceKitDirectItemAction)(id, SEL, id, NSError **);
typedef BOOL (*SpliceKitDirectTwoItemAction)(id, SEL, id, id, NSError **);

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

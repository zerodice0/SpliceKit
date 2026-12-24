//
//  SpliceKitFreezeExtend.m
//  Installs and runs the freeze-frame transition hooks.
//

#import "SpliceKitFreezeExtendInternal.h"

static IMP sOrigDefaultOverlapType;
static IMP sOrigActionAddTransitions;
static IMP sOrigOperationAddTransitions;
static IMP sOrigOperationAddTransitionsAskedRetry;
static IMP sOrigNSAlertRunModal;
static IMP sOrigScheduleTrimmedPrompt;
IMP sOrigDisplayTransitionAlert;
BOOL sFreezeExtendPendingAutoAccept;
BOOL sFreezeExtendDidApply;
BOOL sFreezeExtendForceOverlap;
double sFreezeExtendTargetClipStart = NAN;
static __weak id sFreezeExtendSequence;

void SpliceKit_beginFreezeExtend(id sequence) {
    sFreezeExtendSequence = sequence;
    sFreezeExtendPendingAutoAccept = YES;
}

void SpliceKit_clearFreezeExtendTransientState(void) {
    sFreezeExtendPendingAutoAccept = NO;
    sFreezeExtendForceOverlap = NO;
    sFreezeExtendSequence = nil;
}

BOOL SpliceKit_isFreezeExtendSequence(id sequence) {
    return [NSThread isMainThread] && sFreezeExtendPendingAutoAccept && sFreezeExtendSequence == sequence;
}

static int SpliceKit_swizzled_defaultTransitionOverlapType(id self, SEL cmd) {
    if (SpliceKit_isFreezeExtendSequence(self) && sFreezeExtendForceOverlap) return 2;
    return ((int (*)(id, SEL))sOrigDefaultOverlapType)(self, cmd);
}

static NSModalResponse SpliceKit_swizzled_NSAlert_runModal(NSAlert *self, SEL cmd) {
    if ([NSThread isMainThread] && sFreezeExtendPendingAutoAccept && [self.messageText isEqualToString:
        @"There is not enough extra media beyond clip edges to create the transition."]) {
        sFreezeExtendForceOverlap = YES;
        return 0;
    }
    return ((NSModalResponse (*)(id, SEL))sOrigNSAlertRunModal)(self, cmd);
}

// FCP asks from the main dispatch queue, which then stalls every other main-queue task until
// somebody answers. A transition requested through RPC keeps the trimmed clips.
static void SpliceKit_swizzled_scheduleTrimmedPrompt(id self, SEL cmd, id sequence) {
    if (SpliceKit_isFreezeExtendSequence(sequence)) return;
    ((void (*)(id, SEL, id))sOrigScheduleTrimmedPrompt)(self, cmd, sequence);
}

static BOOL SpliceKit_swizzled_actionAddTransitions(id self, SEL cmd, id spineObjects,
    BOOL before, BOOL after, id effects, int overlap, id *created, id root, int reportErrors, id *error) {
    typedef BOOL (*ActionFn)(id, SEL, id, BOOL, BOOL, id, int, id *, id, int, id *);
    ActionFn original = (ActionFn)sOrigActionAddTransitions;
    if (!SpliceKit_isFreezeExtendSequence(self)) return original(self, cmd, spineObjects, before, after, effects, overlap, created, root, reportErrors, error);
    double savedStart = sFreezeExtendTargetClipStart;
    @try {
        sFreezeExtendTargetClipStart = SpliceKit_transitionTargetStart(spineObjects, root ?: self);
        return original(self, cmd, spineObjects, before, after, effects, sFreezeExtendForceOverlap ? 2 : overlap, created, root, reportErrors, error);
    } @finally {
        sFreezeExtendTargetClipStart = savedStart;
    }
}

static BOOL SpliceKit_swizzled_operationAddTransitions(id self, SEL cmd, id spine, id objects,
    BOOL before, BOOL after, id *created, id effects, CMTime duration,
    int overlap, BOOL reportErrors, id *error) {
    typedef BOOL (*OperationFn)(id, SEL, id, id, BOOL, BOOL, id *, id, CMTime, int, BOOL, id *);
    OperationFn original = (OperationFn)sOrigOperationAddTransitions;
    if (!SpliceKit_isFreezeExtendSequence(self)) return original(self, cmd, spine, objects, before, after, created, effects, duration, overlap, reportErrors, error);
    double savedStart = sFreezeExtendTargetClipStart;
    @try {
        double start = SpliceKit_transitionTargetStart(objects, spine ?: self);
        if (isfinite(start)) sFreezeExtendTargetClipStart = start;
        return original(self, cmd, spine, objects, before, after, created, effects, duration, sFreezeExtendForceOverlap ? 2 : overlap, reportErrors, error);
    } @finally {
        sFreezeExtendTargetClipStart = savedStart;
    }
}

static BOOL SpliceKit_swizzled_operationAddTransitionsAskedRetry(id self, SEL cmd, id spine, id objects,
    BOOL before, BOOL after, id *created, id effects, CMTime duration,
    int overlap, id spare, int reportErrors, int *askedRetry, id *error) {
    typedef BOOL (*OperationFn)(id, SEL, id, id, BOOL, BOOL, id *, id, CMTime, int, id, int, int *, id *);
    OperationFn original = (OperationFn)sOrigOperationAddTransitionsAskedRetry;
    if (!SpliceKit_isFreezeExtendSequence(self)) return original(self, cmd, spine, objects, before, after, created, effects, duration, overlap, spare, reportErrors, askedRetry, error);
    double savedStart = sFreezeExtendTargetClipStart;
    @try {
        double start = SpliceKit_transitionTargetStart(objects, spine ?: self);
        if (isfinite(start)) sFreezeExtendTargetClipStart = start;
        return original(self, cmd, spine, objects, before, after, created, effects, duration, sFreezeExtendForceOverlap ? 2 : overlap, spare, reportErrors, askedRetry, error);
    } @finally {
        sFreezeExtendTargetClipStart = savedStart;
    }
}

static IMP SpliceKit_installTransitionHook(Class cls, SEL sel, IMP replacement) {
    Method method = class_getInstanceMethod(cls, sel);
    return method ? method_setImplementation(method, replacement) : NULL;
}

void SpliceKit_installTransitionFreezeExtendSwizzle(void) {
    Class sequence = objc_getClass("FFAnchoredSequence");
    if (!sequence) return;
    sOrigDefaultOverlapType = SpliceKit_installTransitionHook(sequence,
        @selector(defaultTransitionOverlapType), (IMP)SpliceKit_swizzled_defaultTransitionOverlapType);
    sOrigDisplayTransitionAlert = SpliceKit_installTransitionHook(sequence,
        @selector(displayTransitionAvailableMediaAlertDialog:), (IMP)SpliceKit_swizzled_displayTransitionAlert);
    sOrigNSAlertRunModal = SpliceKit_installTransitionHook(NSAlert.class,
        @selector(runModal), (IMP)SpliceKit_swizzled_NSAlert_runModal);
    sOrigScheduleTrimmedPrompt = SpliceKit_installTransitionHook(
        object_getClass(objc_getClass("FFAddTransitionUserPrompt")),
        @selector(schedulePromptForClipsTrimmedInSequence:), (IMP)SpliceKit_swizzled_scheduleTrimmedPrompt);
    SEL action = @selector(actionAddTransitionsToSpineObjects:before:after:effects:transitionOverlapType:transitionsCreated:rootItem:reportErrors:error:);
    Method method = class_getInstanceMethod(sequence, action);
    if (method) {
        char reportType[8] = {0};
        method_getArgumentType(method, 9, reportType, sizeof(reportType));
        if (strcmp(reportType, @encode(int)) == 0) {
            sOrigActionAddTransitions = method_setImplementation(method, (IMP)SpliceKit_swizzled_actionAddTransitions);
        }
    }
    sOrigOperationAddTransitions = SpliceKit_installTransitionHook(sequence,
        @selector(operationAddTransitionsToObjectsOnSpineObject:spineObjectsToAddTransition:before:after:spineTransitionClipsCreated:effects:transitionDuration:transitionOverlapType:reportErrors:error:),
        (IMP)SpliceKit_swizzled_operationAddTransitions);
    sOrigOperationAddTransitionsAskedRetry = SpliceKit_installTransitionHook(sequence,
        @selector(operationAddTransitionsToObjectsOnSpineObject:spineObjectsToAddTransition:before:after:spineTransitionClipsCreated:effects:transitionDuration:transitionOverlapType:spareTransition:reportErrors:askedRetry:error:),
        (IMP)SpliceKit_swizzled_operationAddTransitionsAskedRetry);
}

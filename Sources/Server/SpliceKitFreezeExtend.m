//
//  SpliceKitFreezeExtend.m
//  Hooks Final Cut Pro's transition commands to use freeze frames for missing media.
//

#import "SpliceKitFreezeExtendInternal.h"
#import "SpliceKitTimelineEdit.h"

typedef BOOL (*SpliceKitAddFn)(id, SEL, id, BOOL, BOOL, id, int, id *, id, int, NSError **);

static IMP sOrigDefaultOverlapType, sOrigDisplayAlert, sOrigAddToClips, sOrigAddToObjects;
static IMP sOrigAddToSpineObjects, sOrigScheduleTrimmedPrompt, sOrigPresentTrimmedPrompt, sOrigRunModal;

BOOL sFreezeExtendDidApply;
NSString *sFreezeExtendFailure;
static __weak id sFreezeExtendSequence;
static BOOL sAcceptOverlap;

// The transitions of the running command, and those of the command FCP is asking about.
static NSMutableArray<NSDictionary *> *sRecordedAdds;
static NSArray<NSDictionary *> *sPromptAdds;
static __weak id sPromptSequence;
static BOOL sPresentingPrompt, sUseFreezeFrames;

void SpliceKit_beginFreezeExtend(id sequence) {
    sFreezeExtendDidApply = NO;
    sFreezeExtendFailure = nil;
    sAcceptOverlap = NO;
    sFreezeExtendSequence = sequence;
}

void SpliceKit_endFreezeExtend(void) {
    sAcceptOverlap = NO;
    sFreezeExtendSequence = nil;
}

static BOOL SpliceKit_isFreezeExtendSequence(id sequence) {
    return sequence && [NSThread isMainThread] && sFreezeExtendSequence == sequence;
}

#pragma mark - Adding transitions

static BOOL SpliceKit_swizzled_addToObjects(id self, SEL cmd, id spine, id objects,
    BOOL before, BOOL after, id *created, id effects, CMTime duration,
    int overlap, id spare, int reportErrors, int *askedRetry, NSError **error) {
    typedef BOOL (*AddFn)(id, SEL, id, id, BOOL, BOOL, id *, id, CMTime, int, id, int, int *, NSError **);
    if (SpliceKit_isFreezeExtendSequence(self)) {
        if (sAcceptOverlap) {
            overlap = 2;
        } else {
            NSError *failure = nil;
            if (!SpliceKit_addFreezeFrameHandles(self, objects, before, after, duration, &sFreezeExtendDidApply, &failure)) {
                sFreezeExtendFailure = failure.localizedDescription ?: @"Final Cut Pro could not add a freeze frame";
                SpliceKit_log(@"[FreezeExtend] %@", sFreezeExtendFailure);
                if (error) *error = failure;
                return NO;
            }
        }
    }
    return ((AddFn)sOrigAddToObjects)(self, cmd, spine, objects, before, after, created, effects,
                                      duration, overlap, spare, reportErrors, askedRetry, error);
}

static BOOL SpliceKit_swizzled_addToSpineObjects(id self, SEL cmd, id objects, BOOL before, BOOL after,
    id effects, int overlap, id *created, id root, int reportErrors, NSError **error) {
    BOOL added = ((SpliceKitAddFn)sOrigAddToSpineObjects)(self, cmd, objects, before, after, effects,
                                                          overlap, created, root, reportErrors, error);
    if (added && objects && [NSThread isMainThread]) {
        NSMutableDictionary *add = [@{@"objects": [objects copy], @"before": @(before), @"after": @(after)} mutableCopy];
        add[@"effects"] = effects;
        add[@"root"] = root;
        [sRecordedAdds addObject:add];
    }
    return added;
}

static void SpliceKit_swizzled_addToClips(id self, SEL cmd, id clips, int overlap, id block) {
    void (*original)(id, SEL, id, int, id) = (void *)sOrigAddToClips;
    if (![NSThread isMainThread]) { original(self, cmd, clips, overlap, block); return; }
    NSMutableArray *outer = sRecordedAdds;
    sRecordedAdds = [NSMutableArray array];
    @try { original(self, cmd, clips, overlap, block); }
    @finally { sRecordedAdds = outer; }
}

#pragma mark - Older versions ask before overlapping clips

static int SpliceKit_swizzled_defaultOverlapType(id self, SEL cmd) {
    if (sAcceptOverlap && SpliceKit_isFreezeExtendSequence(self)) return 2;
    return ((int (*)(id, SEL))sOrigDefaultOverlapType)(self, cmd);
}

// Reached only when a clip cannot be frozen. A request has nobody to ask, so clips overlap.
static char SpliceKit_swizzled_displayAlert(id self, SEL cmd, char *result) {
    if (!SpliceKit_isFreezeExtendSequence(self)) {
        return ((char (*)(id, SEL, char *))sOrigDisplayAlert)(self, cmd, result);
    }
    sAcceptOverlap = YES;
    if (result) *result = 1;
    return 1;
}

#pragma mark - "Clips were trimmed" prompt

// FCP asks from the main dispatch queue, which then stalls every other main-queue task until
// somebody answers. A transition requested through RPC keeps the trimmed clips.
static void SpliceKit_swizzled_scheduleTrimmedPrompt(id self, SEL cmd, id sequence) {
    if (SpliceKit_isFreezeExtendSequence(sequence)) return;
    sPromptAdds = [sRecordedAdds copy];
    sPromptSequence = sequence;
    ((void (*)(id, SEL, id))sOrigScheduleTrimmedPrompt)(self, cmd, sequence);
}

static NSModalResponse SpliceKit_swizzled_runModal(NSAlert *self, SEL cmd) {
    NSModalResponse (*original)(id, SEL) = (void *)sOrigRunModal;
    if (!sPresentingPrompt || self.buttons.count != 2) return original(self, cmd);
    sPresentingPrompt = NO;
    [self addButtonWithTitle:@"Use Freeze Frames"];
    NSModalResponse response = original(self, cmd);
    if (response != NSAlertThirdButtonReturn) return response;
    sUseFreezeFrames = YES;
    return NSAlertSecondButtonReturn; // Remove Transition
}

static void SpliceKit_addAgainWithFreezeFrames(id sequence, NSArray<NSDictionary *> *adds, NSString *actionName) {
    SEL add = @selector(operationAddTransitionsToSpineObjects:before:after:effects:transitionOverlapType:transitionsCreated:rootItem:reportErrors:error:);
    SpliceKit_beginFreezeExtend(sequence);
    NSString *failure = SpliceKit_performLibraryEdit(sequence, actionName ?: @"Add Transition", ^NSString *{
        for (NSDictionary *request in adds) {
            NSError *error = nil;
            if (!((SpliceKitAddFn)objc_msgSend)(sequence, add, request[@"objects"], [request[@"before"] boolValue],
                    [request[@"after"] boolValue], request[@"effects"], 1, NULL, request[@"root"], NO, &error)) {
                return error.localizedDescription ?: @"Final Cut Pro could not add the transition";
            }
        }
        return nil;
    });
    SpliceKit_endFreezeExtend();
    if (!failure) return;
    SpliceKit_log(@"[FreezeExtend] %@", failure);
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"The transition could not be added with freeze frames.";
    alert.informativeText = failure;
    [alert runModal];
}

static void SpliceKit_swizzled_presentTrimmedPrompt(id self, SEL cmd, id undoHandler, id actionName) {
    void (*original)(id, SEL, id, id) = (void *)sOrigPresentTrimmedPrompt;
    NSArray *adds = sPromptAdds;
    id sequence = sPromptSequence;
    sPromptAdds = nil;
    sUseFreezeFrames = NO;
    sPresentingPrompt = adds.count > 0 && sequence;
    @try { original(self, cmd, undoHandler, actionName); }
    @finally { sPresentingPrompt = NO; }
    if (!sUseFreezeFrames) return;
    sUseFreezeFrames = NO;
    // FCP leaves the transition alone if another edit followed it.
    id undoManager = ((id (*)(id, SEL))objc_msgSend)(undoHandler, @selector(undoManager));
    if ([undoManager canRedo]) SpliceKit_addAgainWithFreezeFrames(sequence, adds, actionName);
}

static IMP SpliceKit_installTransitionHook(Class cls, SEL sel, IMP replacement) {
    Method method = class_getInstanceMethod(cls, sel);
    return method ? method_setImplementation(method, replacement) : NULL;
}

void SpliceKit_installTransitionFreezeExtendSwizzle(void) {
    Class sequence = objc_getClass("FFAnchoredSequence");
    if (!sequence) return;
    sOrigDefaultOverlapType = SpliceKit_installTransitionHook(sequence,
        @selector(defaultTransitionOverlapType), (IMP)SpliceKit_swizzled_defaultOverlapType);
    sOrigDisplayAlert = SpliceKit_installTransitionHook(sequence,
        @selector(displayTransitionAvailableMediaAlertDialog:), (IMP)SpliceKit_swizzled_displayAlert);
    sOrigAddToObjects = SpliceKit_installTransitionHook(sequence,
        @selector(operationAddTransitionsToObjectsOnSpineObject:spineObjectsToAddTransition:before:after:spineTransitionClipsCreated:effects:transitionDuration:transitionOverlapType:spareTransition:reportErrors:askedRetry:error:),
        (IMP)SpliceKit_swizzled_addToObjects);

    // Versions that trim first and ask afterwards.
    Class prompt = object_getClass(objc_getClass("FFAddTransitionUserPrompt"));
    if (!prompt) return;
    sOrigAddToSpineObjects = SpliceKit_installTransitionHook(sequence,
        @selector(operationAddTransitionsToSpineObjects:before:after:effects:transitionOverlapType:transitionsCreated:rootItem:reportErrors:error:),
        (IMP)SpliceKit_swizzled_addToSpineObjects);
    sOrigAddToClips = SpliceKit_installTransitionHook(sequence,
        @selector(addTransitionsToClips:transitionOverlapType:usingBlock:), (IMP)SpliceKit_swizzled_addToClips);
    sOrigScheduleTrimmedPrompt = SpliceKit_installTransitionHook(prompt,
        @selector(schedulePromptForClipsTrimmedInSequence:), (IMP)SpliceKit_swizzled_scheduleTrimmedPrompt);
    sOrigPresentTrimmedPrompt = SpliceKit_installTransitionHook(prompt,
        @selector(presentPromptForClipsTrimmedWithUndoHandler:committedActionName:), (IMP)SpliceKit_swizzled_presentTrimmedPrompt);
    sOrigRunModal = SpliceKit_installTransitionHook(NSAlert.class, @selector(runModal), (IMP)SpliceKit_swizzled_runModal);
}

//
//  SpliceKitTimelineEdit.m
//  SpliceKit - Builds timeline objects in place, without a temporary project or the pasteboard.
//

#import "SpliceKitTimelineEdit.h"

#if defined(__x86_64__)
#define STRET_MSG objc_msgSend_stret
#else
#define STRET_MSG objc_msgSend
#endif

// Edits this file has open on the main thread. Their nested edits are safe.
static NSUInteger sOpenEdits = 0;

NSString *SpliceKit_openEditError(id object) {
    id handler = [object respondsToSelector:@selector(undoHandler)]
        ? ((id (*)(id, SEL))objc_msgSend)(object, @selector(undoHandler)) : nil;
    if (![handler respondsToSelector:@selector(actionLevel)]) return nil;
    return ((NSUInteger (*)(id, SEL))objc_msgSend)(handler, @selector(actionLevel)) > 0
        ? @"Final Cut Pro is still running another edit. Try again when it finishes." : nil;
}

// Runs `edit` inside one native action on `object`, which owns the library lock and undo step.
static NSString *SpliceKit_runEdit(id object, NSString *name, NSString *(^edit)(void)) {
    SEL beginSel = @selector(actionBegin:animationHint:deferUpdates:);
    SEL endSel = @selector(actionEnd:save:error:);
    SEL contextSel = @selector(performBlockUsingLibrary:scopeLabel:block:);
    Class contextClass = objc_getClass("FFLibraryContext");
    if (![object respondsToSelector:beginSel] || ![object respondsToSelector:endSel] ||
        ![object respondsToSelector:@selector(library)] || ![contextClass respondsToSelector:contextSel]) {
        return @"This version of Final Cut Pro does not support direct timeline edits";
    }
    // The run loop of a long import or export also runs our blocks. An edit begun there
    // would join, and could close, the edit that is still open.
    NSString *openEdit = sOpenEdits ? nil : SpliceKit_openEditError(object);
    if (openEdit) return openEdit;

    __block NSString *failure = nil;
    void (^body)(void) = ^{
        ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(object, beginSel, name, nil, YES);
        sOpenEdits++;
        @try {
            failure = edit();
        } @catch (NSException *e) {
            failure = [NSString stringWithFormat:@"Exception: %@", e.reason];
        } @finally {
            sOpenEdits--;
        }
        NSError *error = nil;
        BOOL ended = ((BOOL (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(
            object, endSel, name, failure == nil, &error);
        if (!ended && !failure) {
            failure = error.localizedDescription ?: @"Final Cut Pro could not commit the edit";
        }
    };
    @try {
        // Caption roles resolve only while their library is the current one.
        ((void (*)(id, SEL, id, id, dispatch_block_t))objc_msgSend)(
            contextClass, contextSel, ((id (*)(id, SEL))objc_msgSend)(object, @selector(library)),
            @"SpliceKit", body);
    } @catch (NSException *e) {
        failure = [NSString stringWithFormat:@"Exception: %@", e.reason];
    }
    return failure;
}

NSString *SpliceKit_performTimelineEdit(NSString *name, NSString *(^edit)(id timeline, id sequence, id root)) {
    // Stays set when the main thread is too busy to start the block.
    __block NSString *failure = @"Final Cut Pro is busy and did not start the edit";
    SpliceKit_executeOnMainThread(^{
        id timeline = SpliceKit_getActiveTimelineModule();
        id sequence = timeline ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
        if (!sequence) {
            failure = @"No active timeline. Open a project first.";
            return;
        }
        id root = [timeline respondsToSelector:@selector(rootItem)]
            ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(rootItem)) : nil;
        if (!root) root = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
        failure = root ? SpliceKit_runEdit(sequence, name, ^NSString *{ return edit(timeline, sequence, root); })
                       : @"This version of Final Cut Pro does not support direct timeline edits";
    });
    return failure;
}

NSString *SpliceKit_performLibraryEdit(id object, NSString *name, NSString *(^edit)(void)) {
    __block NSString *failure = @"Final Cut Pro is busy and did not start the edit";
    SpliceKit_executeOnMainThread(^{
        failure = SpliceKit_runEdit(object, name, edit);
    });
    return failure;
}

NSString *SpliceKit_connectTimelineItem(id sequence, id root, id item, CMTime start) {
    SEL anchorSel = @selector(operationAnchorItem:withAnchorInLocalTime:atTime:inContainer:inContainerAnchorLane:alignToParent:error:);
    if (![sequence respondsToSelector:anchorSel]) return @"This version of Final Cut Pro cannot connect clips directly";
    NSError *error = nil;
    BOOL anchored = ((BOOL (*)(id, SEL, id, CMTime, CMTime, id, long long, BOOL, NSError **))objc_msgSend)(
        sequence, anchorSel, item, kCMTimeZero, start, root, 1, NO, &error);
    return anchored ? nil : error.localizedDescription ?: @"Final Cut Pro could not connect the item";
}

NSString *SpliceKit_captionFormatName(NSString *format) {
    NSString *name = [format.uppercaseString stringByReplacingOccurrencesOfString:@"-" withString:@""];
    Class roleClass = objc_getClass("FFRole");
    SEL validSel = @selector(isValidCaptionRoleFormat:);
    if (!name.length || ![roleClass respondsToSelector:validSel]) return nil;
    return ((BOOL (*)(id, SEL, id))objc_msgSend)(roleClass, validSel, name) ? name : nil;
}

NSString *SpliceKit_addCaption(id sequence, id root, NSString *text, CMTime start, CMTime duration,
                               NSString *format, NSString *language) {
    SEL createSel = @selector(createCaptionWithText:duration:captionFormat:languageIdentifier:);
    if (![sequence respondsToSelector:createSel]) return @"This version of Final Cut Pro cannot create captions directly";
    id caption = ((id (*)(id, SEL, id, CMTime, id, id))objc_msgSend)(
        sequence, createSel, text, duration, format, language);
    if (!caption) return @"Final Cut Pro could not create a caption";
    // A new caption starts at one hour; imported captions start at zero.
    ((void (*)(id, SEL, CMTimeRange))objc_msgSend)(
        caption, @selector(setClippedRange:), CMTimeRangeMake(kCMTimeZero, duration));
    return SpliceKit_connectTimelineItem(sequence, root, caption, start);
}

id SpliceKit_newTitlePrototype(NSString *templateName, CMTime frameDuration) {
    Class effectClass = objc_getClass("FFEffect");
    Class titleClass = objc_getClass("FFAnchoredGeneratorComponent");
    SEL findSel = @selector(firstRegisteredEffectIDContainingSubstring:);
    SEL initSel = @selector(initWithEffectID:loadEffectInForeground:duration:sampleDuration:);
    if (![effectClass respondsToSelector:findSel] || ![titleClass instancesRespondToSelector:initSel]) return nil;
    NSString *effectID = ((id (*)(id, SEL, id))objc_msgSend)(effectClass, findSel, templateName);
    if (!effectID) return nil;
    typedef id (*InitTitle)(__attribute__((ns_consumed)) id, SEL, id, BOOL, CMTime, CMTime)
        __attribute__((ns_returns_retained));
    return ((InitTitle)objc_msgSend)([titleClass alloc], initSel, effectID, YES, frameDuration, frameDuration);
}

id SpliceKit_copyTitle(id prototype, CMTime duration) {
    id title = [prototype copy];
    CMTimeRange range = ((CMTimeRange (*)(id, SEL))STRET_MSG)(title, @selector(clippedRange));
    range.duration = duration;
    ((void (*)(id, SEL, CMTimeRange))objc_msgSend)(title, @selector(setClippedRange:), range);
    return title;
}

BOOL SpliceKit_saveMotionChannel(id effect, id channel) {
    SEL ozSel = @selector(ozChannel), saveSel = @selector(saveDataForChannel:writeDescendants:);
    if (![channel respondsToSelector:ozSel] || ![effect respondsToSelector:saveSel]) return NO;
    void *ozChannel = ((void *(*)(id, SEL))objc_msgSend)(channel, ozSel);
    if (!ozChannel) return NO;
    ((void (*)(id, SEL, void *, BOOL))objc_msgSend)(effect, saveSel, ozChannel, YES);
    return YES;
}

id SpliceKit_projectSequence(id item) {
    SEL recordSel = @selector(targetSequenceRecord);
    id record = [item respondsToSelector:recordSel] ? ((id (*)(id, SEL))objc_msgSend)(item, recordSel) : nil;
    return record ? ((id (*)(id, SEL))objc_msgSend)(record, @selector(sequence)) : item;
}

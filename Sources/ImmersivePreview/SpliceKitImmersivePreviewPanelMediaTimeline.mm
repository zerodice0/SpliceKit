//
//  SpliceKitImmersivePreviewPanelMediaTimeline.mm
//  Queries the Final Cut Pro timeline and maps the playhead to a clip and source time.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

typedef struct { SKIP_CMTime start; SKIP_CMTime duration; } SKIP_CMTimeRange;

id SKIPActiveEditorContainerForPreview(void) {
    if (![NSThread isMainThread]) return nil;

    @try {
        id app = [NSApplication sharedApplication];
        id delegate = [app delegate];
        if (!delegate) return nil;

        SEL activeEditorContainerSel = @selector(activeEditorContainer);
        if ([delegate respondsToSelector:activeEditorContainerSel]) {
            id editorContainer = ((id (*)(id, SEL))objc_msgSend)(delegate, activeEditorContainerSel);
            if (editorContainer) return editorContainer;
        }

        SEL mainEditorContainerSel = NSSelectorFromString(@"mainEditorContainer");
        if ([delegate respondsToSelector:mainEditorContainerSel]) {
            return ((id (*)(id, SEL))objc_msgSend)(delegate, mainEditorContainerSel);
        }
    } @catch (NSException *exception) {
        SpliceKit_log(@"[ImmersivePreview] Active editor container lookup failed: %@",
                      exception.reason ?: exception.name);
    }

    return nil;
}

static BOOL SKIPInvokeCMTimeNoArgs(id target, SEL selector, SKIP_CMTime *outTime) {
    if (outTime) *outTime = (SKIP_CMTime){0, 0, 0, 0};
    if (!target || !selector || ![target respondsToSelector:selector]) return NO;

    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (!signature || signature.methodReturnLength != sizeof(SKIP_CMTime)) return NO;

    @try {
        NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
        invocation.target = target;
        invocation.selector = selector;
        [invocation invoke];
        SKIP_CMTime value = {0, 0, 0, 0};
        [invocation getReturnValue:&value];
        if (value.timescale <= 0) return NO;
        if (outTime) *outTime = value;
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static BOOL SKIPInvokeCMTimeWithTimeAndObject(id target,
                                             SEL selector,
                                             SKIP_CMTime time,
                                             id object,
                                             SKIP_CMTime *outTime) {
    if (outTime) *outTime = (SKIP_CMTime){0, 0, 0, 0};
    if (!target || !selector || ![target respondsToSelector:selector]) return NO;

    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (!signature || signature.numberOfArguments < 4 ||
        signature.methodReturnLength != sizeof(SKIP_CMTime)) {
        return NO;
    }

    @try {
        NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
        invocation.target = target;
        invocation.selector = selector;
        [invocation setArgument:&time atIndex:2];
        id objectArg = object;
        [invocation setArgument:&objectArg atIndex:3];
        [invocation invoke];
        SKIP_CMTime value = {0, 0, 0, 0};
        [invocation getReturnValue:&value];
        if (value.timescale <= 0) return NO;
        if (outTime) *outTime = value;
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static BOOL SKIPInvokeCMTimeRangeWithObject(id target,
                                            SEL selector,
                                            id object,
                                            SKIP_CMTimeRange *outRange) {
    if (outRange) *outRange = (SKIP_CMTimeRange){{0, 0, 0, 0}, {0, 0, 0, 0}};
    if (!target || !selector || ![target respondsToSelector:selector]) return NO;

    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (!signature || signature.numberOfArguments < 3 ||
        signature.methodReturnLength != sizeof(SKIP_CMTimeRange)) {
        return NO;
    }

    @try {
        NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
        invocation.target = target;
        invocation.selector = selector;
        id objectArg = object;
        [invocation setArgument:&objectArg atIndex:2];
        [invocation invoke];
        SKIP_CMTimeRange range = {{0, 0, 0, 0}, {0, 0, 0, 0}};
        [invocation getReturnValue:&range];
        if (range.start.timescale <= 0 || range.duration.timescale <= 0) return NO;
        if (outRange) *outRange = range;
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

id SKIPActiveTimelineModuleForPreview(void) {
    if (![NSThread isMainThread]) return nil;

    @try {
        id app = [NSApplication sharedApplication];
        id delegate = [app delegate];
        if (!delegate) return nil;

        id editorContainer = nil;
        SEL activeEditorContainerSel = @selector(activeEditorContainer);
        if ([delegate respondsToSelector:activeEditorContainerSel]) {
            editorContainer = ((id (*)(id, SEL))objc_msgSend)(delegate, activeEditorContainerSel);
        }

        SEL mainEditorContainerSel = NSSelectorFromString(@"mainEditorContainer");
        if (!editorContainer && [delegate respondsToSelector:mainEditorContainerSel]) {
            editorContainer = ((id (*)(id, SEL))objc_msgSend)(delegate, mainEditorContainerSel);
        }

        SEL timelineModuleSel = NSSelectorFromString(@"timelineModule");
        if (editorContainer && [editorContainer respondsToSelector:timelineModuleSel]) {
            id timeline = ((id (*)(id, SEL))objc_msgSend)(editorContainer, timelineModuleSel);
            if (timeline) return timeline;
        }

        SEL activeEditorModuleSel = @selector(activeEditorModule);
        if ([delegate respondsToSelector:activeEditorModuleSel]) {
            return ((id (*)(id, SEL))objc_msgSend)(delegate, activeEditorModuleSel);
        }
    } @catch (NSException *exception) {
        SpliceKit_log(@"[ImmersivePreview] Active timeline lookup failed: %@",
                      exception.reason ?: exception.name);
    }

    return nil;
}

static BOOL SKIPItemBoundsInContext(id context, id item, double *outStart, double *outEnd) {
    if (!context || !item || !outStart || !outEnd) return NO;

    SEL startSel = @selector(timelineStartTime);
    SEL durSel = @selector(duration);
    if ([item respondsToSelector:startSel] && [item respondsToSelector:durSel]) {
        SKIP_CMTime start = {0, 0, 0, 0};
        SKIP_CMTime duration = {0, 0, 0, 0};
        SKIPInvokeCMTimeNoArgs(item, startSel, &start);
        SKIPInvokeCMTimeNoArgs(item, durSel, &duration);
        if (start.timescale > 0 && duration.timescale > 0) {
            *outStart = (double)start.value / (double)start.timescale;
            *outEnd = *outStart + ((double)duration.value / (double)duration.timescale);
            return YES;
        }
    }

    SEL rangeSel = NSSelectorFromString(@"effectiveRangeOfObject:");
    if (![context respondsToSelector:rangeSel]) return NO;

    SKIP_CMTimeRange range = {{0, 0, 0, 0}, {0, 0, 0, 0}};
    SKIPInvokeCMTimeRangeWithObject(context, rangeSel, item, &range);
    if (range.start.timescale <= 0 || range.duration.timescale <= 0) return NO;

    *outStart = (double)range.start.value / (double)range.start.timescale;
    *outEnd = *outStart + ((double)range.duration.value / (double)range.duration.timescale);
    return YES;
}

BOOL SKIPCurrentTimelineTimeAndContext(SKIP_CMTime *outPlayhead, id *outContext, id *outSequence) {
    if (outPlayhead) *outPlayhead = (SKIP_CMTime){0, 0, 0, 0};
    if (outContext) *outContext = nil;
    if (outSequence) *outSequence = nil;

    id timeline = SKIPActiveTimelineModuleForPreview();
    if (!timeline) return NO;

    id sequence = [timeline respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence))
        : nil;
    if (!sequence) return NO;

    id primaryObject = [sequence respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
        : nil;

    SEL timeSel = NSSelectorFromString(@"currentSequenceTime");
    if (![timeline respondsToSelector:timeSel]) {
        timeSel = @selector(playheadTime);
    }
    if (![timeline respondsToSelector:timeSel]) return NO;

    SKIP_CMTime playhead = {0, 0, 0, 0};
    SKIPInvokeCMTimeNoArgs(timeline, timeSel, &playhead);
    if (playhead.timescale <= 0) return NO;

    if (outPlayhead) *outPlayhead = playhead;
    if (outContext) *outContext = primaryObject ?: sequence;
    if (outSequence) *outSequence = sequence;
    return YES;
}

static BOOL SKIPClipTrimStartSeconds(id item, double *outTrimStartSeconds) {
    if (outTrimStartSeconds) *outTrimStartSeconds = 0.0;
    if (!item) return NO;

    SEL trimmedOffsetSel = NSSelectorFromString(@"trimmedOffset");
    if ([item respondsToSelector:trimmedOffsetSel]) {
        SKIP_CMTime trimmedOffset = {0, 0, 0, 0};
        SKIPInvokeCMTimeNoArgs(item, trimmedOffsetSel, &trimmedOffset);
        if (trimmedOffset.timescale > 0) {
            if (outTrimStartSeconds) *outTrimStartSeconds = SKIPSecondsFromCMTime(trimmedOffset);
            return YES;
        }
    }

    SEL clippedRangeSel = NSSelectorFromString(@"clippedRange");
    if ([item respondsToSelector:clippedRangeSel]) {
        SKIP_CMTimeRange clippedRange = {{0, 0, 0, 0}, {0, 0, 0, 0}};
        NSMethodSignature *signature = [item methodSignatureForSelector:clippedRangeSel];
        if (signature && signature.methodReturnLength == sizeof(SKIP_CMTimeRange)) {
            @try {
                NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
                invocation.target = item;
                invocation.selector = clippedRangeSel;
                [invocation invoke];
                [invocation getReturnValue:&clippedRange];
            } @catch (__unused NSException *exception) {
            }
        }
        if (clippedRange.start.timescale > 0) {
            if (outTrimStartSeconds) *outTrimStartSeconds = SKIPSecondsFromCMTime(clippedRange.start);
            return YES;
        }
    }

    SEL trimStartSel = NSSelectorFromString(@"trimStartTime");
    if ([item respondsToSelector:trimStartSel]) {
        SKIP_CMTime trimStart = {0, 0, 0, 0};
        SKIPInvokeCMTimeNoArgs(item, trimStartSel, &trimStart);
        if (trimStart.timescale > 0) {
            if (outTrimStartSeconds) *outTrimStartSeconds = SKIPSecondsFromCMTime(trimStart);
            return YES;
        }
    }

    return NO;
}

BOOL SKIPClipSourceSecondsAtPlayhead(id item,
                                            id context,
                                            SKIP_CMTime playhead,
                                            double maxSourceSeconds,
                                            double *outPlayheadSeconds,
                                            double *outClipStartSeconds,
                                            double *outClipEndSeconds,
                                            double *outSourceSeconds) {
    if (outPlayheadSeconds) *outPlayheadSeconds = 0.0;
    if (outClipStartSeconds) *outClipStartSeconds = 0.0;
    if (outClipEndSeconds) *outClipEndSeconds = 0.0;
    if (outSourceSeconds) *outSourceSeconds = 0.0;
    if (!item || !context || playhead.timescale <= 0) return NO;

    double clipStart = 0.0, clipEnd = 0.0;
    if (!SKIPItemBoundsInContext(context, item, &clipStart, &clipEnd)) return NO;

    double playheadSeconds = SKIPSecondsFromCMTime(playhead);
    if (playheadSeconds < clipStart - 0.001 || playheadSeconds > clipEnd + 0.001) return NO;

    double clipDurationSeconds = MAX(0.0, clipEnd - clipStart);
    double sourceDurationSeconds = maxSourceSeconds > 0.0 ? maxSourceSeconds : clipDurationSeconds;
    double localSeconds = 0.0;
    BOOL hasSaneLocalSeconds = NO;
    SEL localTimeSel = NSSelectorFromString(@"containerToLocalTime:container:");
    if ([item respondsToSelector:localTimeSel]) {
        SKIP_CMTime localTime = {0, 0, 0, 0};
        SKIPInvokeCMTimeWithTimeAndObject(item, localTimeSel, playhead, context, &localTime);
        if (localTime.timescale > 0) {
            localSeconds = SKIPSecondsFromCMTime(localTime);
            hasSaneLocalSeconds = (localSeconds >= -0.001 &&
                                   localSeconds <= (sourceDurationSeconds + 0.25));
            if (hasSaneLocalSeconds) {
                localSeconds = SKIPClamp(localSeconds, 0.0, MAX(sourceDurationSeconds, clipDurationSeconds));
            }
        }
    }

    double trimStartSeconds = 0.0;
    BOOL hasSaneTrimStart = SKIPClipTrimStartSeconds(item, &trimStartSeconds) &&
        trimStartSeconds >= -0.001 &&
        trimStartSeconds <= MAX(0.0, sourceDurationSeconds - MIN(clipDurationSeconds, sourceDurationSeconds) + 0.25);

    double sourceSeconds = MAX(0.0, playheadSeconds - clipStart);
    if (hasSaneLocalSeconds) {
        if (hasSaneTrimStart && localSeconds <= (clipDurationSeconds + 0.25)) {
            sourceSeconds = trimStartSeconds + localSeconds;
        } else {
            sourceSeconds = localSeconds;
        }
    } else if (hasSaneTrimStart) {
        sourceSeconds = trimStartSeconds + MAX(0.0, playheadSeconds - clipStart);
    }
    sourceSeconds = SKIPClamp(sourceSeconds, 0.0, MAX(sourceDurationSeconds, clipDurationSeconds));

    if (outPlayheadSeconds) *outPlayheadSeconds = playheadSeconds;
    if (outClipStartSeconds) *outClipStartSeconds = clipStart;
    if (outClipEndSeconds) *outClipEndSeconds = clipEnd;
    if (outSourceSeconds) *outSourceSeconds = sourceSeconds;
    return YES;
}

id SKIPTimelineClipNearPlayhead(void) {
    id timeline = SKIPActiveTimelineModuleForPreview();
    if (!timeline) return nil;

    id sequence = [timeline respondsToSelector:@selector(sequence)]
        ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence))
        : nil;
    if (!sequence) return nil;

    id primaryObject = [sequence respondsToSelector:@selector(primaryObject)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
        : nil;
    id itemsSource = nil;
    if (primaryObject && [primaryObject respondsToSelector:@selector(containedItems)]) {
        itemsSource = ((id (*)(id, SEL))objc_msgSend)(primaryObject, @selector(containedItems));
    } else if ([sequence respondsToSelector:@selector(containedItems)]) {
        itemsSource = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(containedItems));
    }
    if (![itemsSource isKindOfClass:[NSArray class]] || [(NSArray *)itemsSource count] == 0) {
        return nil;
    }

    NSArray *items = (NSArray *)itemsSource;
    if (items.count == 1) return items.firstObject;

    SEL timeSel = NSSelectorFromString(@"currentSequenceTime");
    if (![timeline respondsToSelector:timeSel]) {
        timeSel = @selector(playheadTime);
    }
    if (![timeline respondsToSelector:timeSel]) return items.firstObject;

    SKIP_CMTime playhead = {0, 0, 0, 0};
    SKIPInvokeCMTimeNoArgs(timeline, timeSel, &playhead);
    if (playhead.timescale <= 0) return items.firstObject;
    double playheadSeconds = (double)playhead.value / (double)playhead.timescale;

    id context = primaryObject ?: sequence;
    for (id item in items) {
        NSString *className = NSStringFromClass([item class]);
        if ([className containsString:@"Transition"]) continue;

        double start = 0.0, end = 0.0;
        if (!SKIPItemBoundsInContext(context, item, &start, &end)) continue;
        if (playheadSeconds >= start - 0.001 && playheadSeconds <= end + 0.001) {
            return item;
        }
    }

    return items.firstObject;
}

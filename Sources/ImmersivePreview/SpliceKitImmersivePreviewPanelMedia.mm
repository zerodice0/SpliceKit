//
//  SpliceKitImmersivePreviewPanelMedia.mm
//  Finds selected media and timeline clips, maps playhead time to source time, and reads immersive BRAW metadata.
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

NSDictionary *SKIPDescribeImmersiveClipAtPath(NSString *path, NSError **error) {
    NSString *standardizedPath = path.stringByStandardizingPath ?: @"";
    if (standardizedPath.length == 0) {
        if (error) *error = SKIPImmersivePreviewError(-21, @"No immersive BRAW path was provided");
        return nil;
    }
    if (!standardizedPath.isAbsolutePath) {
        if (error) *error = SKIPImmersivePreviewError(-21, @"Immersive BRAW path must be absolute");
        return nil;
    }
    if (![[standardizedPath.pathExtension lowercaseString] isEqualToString:@"braw"]) {
        if (error) *error = SKIPImmersivePreviewError(-21, @"Immersive preview only supports .braw files");
        return nil;
    }
    BOOL isDirectory = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:standardizedPath isDirectory:&isDirectory] || isDirectory) {
        if (error) *error = SKIPImmersivePreviewError(-21, @"Immersive BRAW file does not exist");
        return nil;
    }

    NSDictionary *description = SpliceKit_handleBRAWDescribeImmersive(@{
        @"path": standardizedPath,
        @"motionPreviewCount": @4,
    });
    NSArray *clips = [description[@"clips"] isKindOfClass:[NSArray class]] ? description[@"clips"] : nil;
    NSDictionary *clip = [clips.firstObject isKindOfClass:[NSDictionary class]] ? clips.firstObject : nil;
    NSString *clipError = [clip[@"error"] isKindOfClass:[NSString class]] ? clip[@"error"] : nil;
    if (!clip || clipError.length > 0) {
        if (error) {
            *error = SKIPImmersivePreviewError(-22,
                                               clipError.length > 0
                                                ? clipError
                                                : @"Unable to describe immersive BRAW clip");
        }
        return nil;
    }
    return clip;
}

static NSURL *SKIPFirstFileURLFromArray(id value) {
    if (![value isKindOfClass:[NSArray class]]) return nil;
    NSArray *items = (NSArray *)value;
    if (items.count == 0) return nil;
    id first = items.firstObject;
    return [first isKindOfClass:[NSURL class]] ? first : nil;
}

NSURL *SKIPDirectMediaURLForClipObject(id clip) {
    if (!clip) return nil;

    id clipForMedia = clip;
    SEL primarySel = NSSelectorFromString(@"primaryObject");
    if ([clipForMedia respondsToSelector:primarySel]) {
        id primary = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, primarySel);
        if (primary) clipForMedia = primary;
    }

    SEL containedSel = NSSelectorFromString(@"containedItems");
    if ([clipForMedia respondsToSelector:containedSel]) {
        id contained = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, containedSel);
        if ([contained isKindOfClass:[NSArray class]]) {
            for (id child in (NSArray *)contained) {
                NSString *className = NSStringFromClass([child class]);
                if ([className containsString:@"MediaComponent"] ||
                    [className containsString:@"Asset"] ||
                    [className containsString:@"Clip"]) {
                    clipForMedia = child;
                    break;
                }
            }
        }
    }

    @try {
        SEL originalMediaURLSel = NSSelectorFromString(@"originalMediaURL");
        if ([clipForMedia respondsToSelector:originalMediaURLSel]) {
            id url = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, originalMediaURLSel);
            if ([url isKindOfClass:[NSURL class]]) return url;
        }

        id media = nil;
        SEL mediaSel = NSSelectorFromString(@"media");
        if ([clipForMedia respondsToSelector:mediaSel]) {
            media = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, mediaSel);
        }
        if (media) {
            if ([media respondsToSelector:originalMediaURLSel]) {
                id url = ((id (*)(id, SEL))objc_msgSend)(media, originalMediaURLSel);
                if ([url isKindOfClass:[NSURL class]]) return url;
            }

            SEL repSel = NSSelectorFromString(@"originalMediaRep");
            if ([media respondsToSelector:repSel]) {
                id rep = ((id (*)(id, SEL))objc_msgSend)(media, repSel);
                SEL fileURLsSel = NSSelectorFromString(@"fileURLs");
                if (rep && [rep respondsToSelector:fileURLsSel]) {
                    NSURL *url = SKIPFirstFileURLFromArray(((id (*)(id, SEL))objc_msgSend)(rep, fileURLsSel));
                    if (url) return url;
                }
            }

            repSel = NSSelectorFromString(@"currentRep");
            if ([media respondsToSelector:repSel]) {
                id rep = ((id (*)(id, SEL))objc_msgSend)(media, repSel);
                SEL fileURLsSel = NSSelectorFromString(@"fileURLs");
                if (rep && [rep respondsToSelector:fileURLsSel]) {
                    NSURL *url = SKIPFirstFileURLFromArray(((id (*)(id, SEL))objc_msgSend)(rep, fileURLsSel));
                    if (url) return url;
                }
            }
        }

        SEL refSel = NSSelectorFromString(@"assetMediaReference");
        if ([clipForMedia respondsToSelector:refSel]) {
            id ref = ((id (*)(id, SEL))objc_msgSend)(clipForMedia, refSel);
            SEL resolvedSel = NSSelectorFromString(@"resolvedURL");
            if (ref && [ref respondsToSelector:resolvedSel]) {
                id url = ((id (*)(id, SEL))objc_msgSend)(ref, resolvedSel);
                if ([url isKindOfClass:[NSURL class]]) return url;
            }
        }
    } @catch (__unused NSException *exception) {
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

static NSString *SKIPTimelineClipPathNearPlayheadOnMainThread(void) {
    id item = SKIPTimelineClipNearPlayhead();
    if (!item) return nil;

    NSURL *mediaURL = SKIPDirectMediaURLForClipObject(item);
    NSString *path = mediaURL.path.stringByStandardizingPath;
    return path.length > 0 ? path : nil;
}

NSString *SpliceKit_copyTimelineClipPathNearPlayhead(void) {
    __block NSString *path = nil;
    if ([NSThread isMainThread]) {
        path = SKIPTimelineClipPathNearPlayheadOnMainThread();
    } else {
        SpliceKit_executeOnMainThread(^{
            path = SKIPTimelineClipPathNearPlayheadOnMainThread();
        });
    }
    return path;
}

NSString *SKIPResolveFirstPathFromSelection(void) {
    @try {
        NSString *timelinePath = SpliceKit_copyTimelineClipPathNearPlayhead() ?: @"";
        if (timelinePath.length == 0) return nil;

        NSString *path = SpliceKitBRAWResolveOriginalPathForPublic(timelinePath) ?: @"";
        if (path.length == 0 || ![[path.pathExtension lowercaseString] isEqualToString:@"braw"]) {
            return nil;
        }

        return [[NSURL fileURLWithPath:path] URLByResolvingSymlinksInPath].path.stringByStandardizingPath;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

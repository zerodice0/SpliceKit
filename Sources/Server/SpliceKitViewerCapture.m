//
//  SpliceKitViewerCapture.m
//  Captures screenshots of the viewer, timeline, and inspector.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Capture Viewer Screenshot
static NSView *SpliceKit_findPlayerViewForCapture(NSWindow *mainWindow,
                                                  NSString *requestedViewer,
                                                  NSMutableDictionary *debugInfo) {
    Class playerViewClass = objc_getClass("FFPlayerView");
    if (!playerViewClass || !mainWindow.contentView) return nil;

    NSString *viewer = [requestedViewer isKindOfClass:[NSString class]]
        ? requestedViewer.lowercaseString
        : @"largest";
    BOOL wants360 = [viewer isEqualToString:@"360"] || [viewer isEqualToString:@"native360"];
    BOOL wantsNormal = [viewer isEqualToString:@"normal"] || [viewer isEqualToString:@"flat"];

    if (wants360 || wantsNormal) {
        @try {
            id editorContainer = SpliceKit_getEditorContainer();
            SEL targetModulesSel = NSSelectorFromString(@"targetModules");
            SEL playerModulesSel = NSSelectorFromString(@"playerModules");
            SEL videoModuleSel = NSSelectorFromString(@"videoModule");
            SEL playerViewSel = NSSelectorFromString(@"playerView");
            SEL is360ViewerSel = NSSelectorFromString(@"is360Viewer");

            id targetModules = (editorContainer && [editorContainer respondsToSelector:targetModulesSel])
                ? ((id (*)(id, SEL))objc_msgSend)(editorContainer, targetModulesSel)
                : nil;

            if ([targetModules isKindOfClass:[NSArray class]]) {
                for (id module in (NSArray *)targetModules) {
                    if (![module respondsToSelector:playerModulesSel]) continue;
                    id playerModules = ((id (*)(id, SEL))objc_msgSend)(module, playerModulesSel);
                    if (![playerModules isKindOfClass:[NSArray class]]) continue;

                    for (id playerModule in (NSArray *)playerModules) {
                        id videoModule = ([playerModule respondsToSelector:videoModuleSel])
                            ? ((id (*)(id, SEL))objc_msgSend)(playerModule, videoModuleSel)
                            : nil;
                        if (!videoModule || ![videoModule respondsToSelector:is360ViewerSel]) continue;

                        BOOL is360Viewer = ((BOOL (*)(id, SEL))objc_msgSend)(videoModule, is360ViewerSel);
                        if ((wants360 && !is360Viewer) || (wantsNormal && is360Viewer)) continue;

                        NSView *playerView = nil;
                        if ([videoModule respondsToSelector:playerViewSel]) {
                            playerView = ((id (*)(id, SEL))objc_msgSend)(videoModule, playerViewSel);
                        }
                        if (!playerView && [playerModule respondsToSelector:playerViewSel]) {
                            playerView = ((id (*)(id, SEL))objc_msgSend)(playerModule, playerViewSel);
                        }
                        if (![playerView isKindOfClass:playerViewClass] || playerView.window != mainWindow) {
                            continue;
                        }

                        if (debugInfo) {
                            debugInfo[@"selectedViewer"] = wants360 ? @"360" : @"normal";
                            debugInfo[@"selectedViewClass"] = NSStringFromClass(playerView.class) ?: @"";
                            debugInfo[@"selectedVideoClass"] = NSStringFromClass([videoModule class]) ?: @"";
                        }
                        return playerView;
                    }
                }
            }
        } @catch (NSException *exception) {
            if (debugInfo) {
                debugInfo[@"selectorError"] = exception.reason ?: exception.name ?: @"unknown exception";
            }
        }

        if (debugInfo) debugInfo[@"selectedViewer"] = @"notFound";
        return nil;
    }

    NSView *largestPlayerView = nil;
    CGFloat largestArea = 0;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:mainWindow.contentView];
    for (NSUInteger i = 0; i < queue.count; i++) {
        NSView *view = queue[i];
        if ([view isKindOfClass:playerViewClass]) {
            CGFloat area = view.bounds.size.width * view.bounds.size.height;
            if (area > largestArea) {
                largestArea = area;
                largestPlayerView = view;
            }
        }
        NSArray *subs = [view subviews];
        if (subs) [queue addObjectsFromArray:subs];
    }
    if (debugInfo) debugInfo[@"selectedViewer"] = @"largest";
    return largestPlayerView;
}

static NSView *SpliceKit_findTimelineViewForCapture(NSWindow *window) {
    Class timelineClass = Nil;
    id module = SpliceKit_getActiveTimelineModule();
    if ([module respondsToSelector:@selector(timelineView)]) {
        id view = ((id (*)(id, SEL))objc_msgSend)(module, @selector(timelineView));
        timelineClass = [view class];
    }
    if (!timelineClass) timelineClass = objc_getClass("TLKTimelineView");
    if (!timelineClass || !window.contentView) return nil;

    NSView *largest = nil;
    CGFloat largestArea = 0;
    NSMutableArray<NSView *> *queue = [NSMutableArray arrayWithObject:window.contentView];
    for (NSUInteger i = 0; i < queue.count; i++) {
        NSView *view = queue[i];
        if ([view isKindOfClass:timelineClass]) {
            CGFloat area = view.bounds.size.width * view.bounds.size.height;
            if (area > largestArea) {
                largestArea = area;
                largest = view;
            }
        }
        [queue addObjectsFromArray:view.subviews];
    }
    return largest;
}

static NSView *SpliceKit_findInspectorViewForCapture(NSWindow *window, id requestedClass,
                                                    NSString **matchedClassName) {
    if (!window.contentView) return nil;
    NSMutableArray<Class> *classes = [NSMutableArray array];
    if ([requestedClass isKindOfClass:[NSString class]] && [requestedClass length] > 0) {
        Class cls = objc_getClass([requestedClass UTF8String]);
        if (cls) [classes addObject:cls];
    }
    for (NSString *name in @[@"_FFInspectorContainerView", @"_FFInspectorContainerStackView",
          @"PEInspectorContainerBackgroundView", @"LKFlippedInspectorView", @"FFInspectorRootStackView",
          @"FFInspectorRootOutlineView", @"FFInspectorOutlineView", @"FFInspectorControllerView"]) {
        Class cls = objc_getClass(name.UTF8String);
        if (cls) [classes addObject:cls];
    }
    if (classes.count == 0) return nil;

    // Choose the highest-priority class with a qualifying view; within that
    // class use the tallest view, preserving breadth-first order for ties.
    CGFloat rightThresholdX = window.frame.size.width * 0.55;
    CGFloat bestHeight = 0;
    NSUInteger bestClass = classes.count;
    NSView *bestView = nil;
    NSMutableArray<NSView *> *queue = [NSMutableArray arrayWithObject:window.contentView];
    for (NSUInteger i = 0; i < queue.count; i++) {
        NSView *view = queue[i];
        if (view.bounds.size.width >= 200 && view.bounds.size.height >= 150 && !view.isHidden) {
            for (NSUInteger candidate = 0; candidate <= bestClass && candidate < classes.count; candidate++) {
                if (![view isKindOfClass:classes[candidate]]) continue;
                NSRect frame = [view convertRect:view.bounds toView:nil];
                if (frame.origin.x >= rightThresholdX &&
                    (candidate < bestClass || frame.size.height > bestHeight)) {
                    bestView = view;
                    bestHeight = frame.size.height;
                    bestClass = candidate;
                }
                break;
            }
        }
        [queue addObjectsFromArray:view.subviews];
    }
    if (bestView) *matchedClassName = NSStringFromClass(classes[bestClass]);
    return bestView;
}

typedef NS_ENUM(NSUInteger, SpliceKit_CaptureKind) {
    SpliceKit_CaptureViewer,
    SpliceKit_CaptureTimeline,
    SpliceKit_CaptureInspector,
};

static NSDictionary *SpliceKit_captureWindowRegion(NSDictionary *params, NSString *defaultPath,
                                                   SpliceKit_CaptureKind kind) {
    NSString *outputPath = params[@"path"] ?: defaultPath;
    __block CGImageRef image = NULL;
    __block CGRect cropRect = CGRectNull;
    __block NSString *matchedClass = nil;
    __block NSMutableDictionary *captureDebug = nil;
    __block NSDictionary *error = nil;

    @try {
        SpliceKit_executeOnMainThread(^{
            @try {
                NSWindow *window = NSApp.mainWindow;
                if (!window) {
                    for (NSWindow *candidate in NSApp.windows) {
                        if (candidate.isVisible && (!window || candidate.frame.size.width > window.frame.size.width)) {
                            window = candidate;
                        }
                    }
                }
                if (!window) {
                    error = @{@"error": @"No visible FCP window found"};
                    return;
                }

                NSView *target = nil;
                switch (kind) {
                    case SpliceKit_CaptureViewer: {
                        NSString *requestedViewer = params[@"viewer"] ?: params[@"which"];
                        captureDebug = [NSMutableDictionary dictionary];
                        target = SpliceKit_findPlayerViewForCapture(window, requestedViewer, captureDebug);
                        if (requestedViewer && !target) {
                            error = @{@"error": [NSString stringWithFormat:@"No %@ viewer FFPlayerView found", requestedViewer],
                                      @"capture": captureDebug};
                            return;
                        }
                        break;
                    }
                    case SpliceKit_CaptureTimeline:
                        target = SpliceKit_findTimelineViewForCapture(window);
                        break;
                    case SpliceKit_CaptureInspector: {
                        NSString *name = nil;
                        target = SpliceKit_findInspectorViewForCapture(window, params[@"class_name"], &name);
                        matchedClass = name;
                        break;
                    }
                }

                // Capture the same full window surface to preserve GPU/Metal pixels and
                // the existing fallback when there is no matching subview.
                image = CGWindowListCreateImage(CGRectNull, kCGWindowListOptionIncludingWindow,
                    (CGWindowID)window.windowNumber, kCGWindowImageBoundsIgnoreFraming | kCGWindowImageNominalResolution);
                if (!image) {
                    error = @{@"error": @"CGWindowListCreateImage returned nil — screen recording permission may be needed"};
                    return;
                }
                if (target) {
                    NSRect frame = [target convertRect:target.bounds toView:nil];
                    NSSize windowSize = window.frame.size;
                    CGFloat sx = (CGFloat)CGImageGetWidth(image) / windowSize.width;
                    CGFloat sy = (CGFloat)CGImageGetHeight(image) / windowSize.height;
                    cropRect = CGRectMake(frame.origin.x * sx, (windowSize.height - NSMaxY(frame)) * sy,
                                          frame.size.width * sx, frame.size.height * sy);
                }
            } @catch (NSException *e) {
                error = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
            }
        });
        if (error) return error;

        // For RPC callers, crop, encode and write on the client thread, not
        // while holding FCP's main thread.
        CGImageRef croppedImage = CGRectIsNull(cropRect) ? NULL : CGImageCreateWithImageInRect(image, cropRect);
        int width = (int)CGImageGetWidth(croppedImage ?: image);
        int height = (int)CGImageGetHeight(croppedImage ?: image);
        BOOL cropped = croppedImage != NULL;
        NSData *pngData = nil;
        @try {
            if (croppedImage) {
                NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:croppedImage];
                pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            }
        } @finally {
            if (croppedImage) CGImageRelease(croppedImage);
        }
        if (!pngData) {
            NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
            pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        }
        if (!pngData) return @{@"error": @"Failed to generate PNG data"};
        if (![pngData writeToFile:outputPath atomically:YES]) {
            return @{@"error": [NSString stringWithFormat:@"Failed to write to %@", outputPath]};
        }

        NSMutableDictionary *result = [@{
            @"status": @"ok", @"path": outputPath, @"width": @(width), @"height": @(height),
            @"bytes": @(pngData.length), @"cropped": @(cropped)
        } mutableCopy];
        if (captureDebug) result[@"capture"] = captureDebug;
        if (matchedClass) result[@"matchedClass"] = matchedClass;
        return result;
    } @catch (NSException *e) {
        return @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
    } @finally {
        if (image) CGImageRelease(image);
    }
}

NSDictionary *SpliceKit_handleCaptureViewer(NSDictionary *params) {
    return SpliceKit_captureWindowRegion(params, @"/tmp/splicekit_viewer.png", SpliceKit_CaptureViewer);
}

NSDictionary *SpliceKit_handleCaptureTimeline(NSDictionary *params) {
    return SpliceKit_captureWindowRegion(params, @"/tmp/splicekit_timeline.png", SpliceKit_CaptureTimeline);
}

NSDictionary *SpliceKit_handleCaptureInspector(NSDictionary *params) {
    return SpliceKit_captureWindowRegion(params, @"/tmp/splicekit_inspector.png", SpliceKit_CaptureInspector);
}

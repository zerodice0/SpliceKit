//
//  SpliceKitImmersivePreviewPanelNativeViewer.mm
//  Shows and hides the native Final Cut Pro 360° viewer and normalizes its player modules.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

static id SKIPActivePlayerContainerModuleForPreview(void) {
    if (![NSThread isMainThread]) return nil;

    @try {
        id editorContainer = SKIPActiveEditorContainerForPreview();
        SEL targetModulesSel = NSSelectorFromString(@"targetModules");
        if (!editorContainer || ![editorContainer respondsToSelector:targetModulesSel]) {
            return nil;
        }

        id modules = ((id (*)(id, SEL))objc_msgSend)(editorContainer, targetModulesSel);
        if (![modules isKindOfClass:[NSArray class]]) return nil;

        for (id module in (NSArray *)modules) {
            NSString *className = NSStringFromClass([module class]);
            if ([className isEqualToString:@"PEPlayerContainerModule"]) {
                return module;
            }
            if ([module respondsToSelector:@selector(mode)] &&
                [module respondsToSelector:NSSelectorFromString(@"setMode:")] &&
                [module respondsToSelector:NSSelectorFromString(@"playerModules")]) {
                return module;
            }
        }
    } @catch (NSException *exception) {
        SpliceKit_log(@"[ImmersivePreview] Player container lookup failed: %@",
                      exception.reason ?: exception.name);
    }

    return nil;
}

BOOL SKIPNativeFCP360ViewerIsVisible(void) {
    if (![NSThread isMainThread]) return NO;

    @try {
        id playerContainer = SKIPActivePlayerContainerModuleForPreview();
        if (!playerContainer || ![playerContainer respondsToSelector:@selector(mode)]) return NO;
        NSInteger mode = ((NSInteger (*)(id, SEL))objc_msgSend)(playerContainer, @selector(mode));
        return mode == 8;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

BOOL SKIPOpenNativeFCP360Viewer(BOOL forceRebuild, NSError **error) {
    __block BOOL ok = NO;
    __block NSString *failure = nil;
    void (^openBlock)(void) = ^{
        NSApplication *app = [NSApplication sharedApplication];
        SEL show360Sel = NSSelectorFromString(@"show360:");
        SEL setModeSel = NSSelectorFromString(@"setMode:");
        id playerContainer = SKIPActivePlayerContainerModuleForPreview();
        @try {
            if (playerContainer &&
                [playerContainer respondsToSelector:@selector(mode)] &&
                [playerContainer respondsToSelector:setModeSel]) {
                NSInteger currentMode = ((NSInteger (*)(id, SEL))objc_msgSend)(playerContainer, @selector(mode));
                if (currentMode == 8 && forceRebuild) {
                    NSInteger fallbackMode = 0;
                    if ([playerContainer respondsToSelector:@selector(defaultMode)]) {
                        fallbackMode = ((NSInteger (*)(id, SEL))objc_msgSend)(playerContainer, @selector(defaultMode));
                    }
                    if (fallbackMode == 8) fallbackMode = 0;
                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(playerContainer, setModeSel, fallbackMode);
                    currentMode = fallbackMode;
                }
                if (currentMode != 8) {
                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(playerContainer, setModeSel, 8);
                }
                ok = YES;
                return;
            }

            id delegate = app.delegate;
            if (delegate && [delegate respondsToSelector:show360Sel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(delegate, show360Sel, nil);
                ok = YES;
                return;
            }
            ok = [app sendAction:show360Sel to:nil from:nil];
            if (!ok) {
                failure = @"FCP's native 360 viewer action is not available in the current state";
            }
        } @catch (NSException *exception) {
            failure = exception.reason ?: @"FCP's native 360 viewer action threw an exception";
            ok = NO;
        }
    };

    if ([NSThread isMainThread]) {
        openBlock();
    } else {
        SpliceKit_executeOnMainThread(openBlock);
    }

    if (!ok && error) {
        *error = SKIPImmersivePreviewError(-40, failure ?: @"Unable to open FCP's native 360 viewer");
    }
    return ok;
}

void SKIPCloseNativeFCP360Viewer(void) {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ SKIPCloseNativeFCP360Viewer(); });
        return;
    }

    @try {
        id playerContainer = SKIPActivePlayerContainerModuleForPreview();
        SEL setModeSel = NSSelectorFromString(@"setMode:");
        if (!playerContainer ||
            ![playerContainer respondsToSelector:@selector(mode)] ||
            ![playerContainer respondsToSelector:setModeSel]) {
            return;
        }

        NSInteger currentMode = ((NSInteger (*)(id, SEL))objc_msgSend)(playerContainer, @selector(mode));
        if (currentMode != 8) return;

        NSInteger fallbackMode = 0;
        if ([playerContainer respondsToSelector:@selector(defaultMode)]) {
            fallbackMode = ((NSInteger (*)(id, SEL))objc_msgSend)(playerContainer, @selector(defaultMode));
        }
        if (fallbackMode == 8) fallbackMode = 0;
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(playerContainer, setModeSel, fallbackMode);
    } @catch (NSException *exception) {
        SpliceKit_log(@"[ImmersivePreview] Native 360 viewer close failed: %@",
                      exception.reason ?: exception.name);
    }
}

NSDictionary *SKIPNormalizeNativeFCP360PlayerModules(NSDictionary *clipSummary) {
    if (![NSThread isMainThread]) {
        __block NSDictionary *result = nil;
        SpliceKit_executeOnMainThread(^{
            result = SKIPNormalizeNativeFCP360PlayerModules(clipSummary);
        });
        return result ?: @{};
    }

    NSInteger width = [clipSummary[@"width"] respondsToSelector:@selector(integerValue)] ? [clipSummary[@"width"] integerValue] : 0;
    NSInteger height = [clipSummary[@"height"] respondsToSelector:@selector(integerValue)] ? [clipSummary[@"height"] integerValue] : 0;
    if (width <= 0 || height <= 0) return @{};

    id playerContainer = SKIPActivePlayerContainerModuleForPreview();
    SEL playerModulesSel = NSSelectorFromString(@"playerModules");
    if (!playerContainer || ![playerContainer respondsToSelector:playerModulesSel]) return @{};

    id playerModules = nil;
    @try {
        playerModules = ((id (*)(id, SEL))objc_msgSend)(playerContainer, playerModulesSel);
    } @catch (__unused NSException *exception) {
        return @{};
    }
    if (![playerModules isKindOfClass:[NSArray class]]) return @{};

    NSMutableArray *players = [NSMutableArray array];
    CGRect rectangularBounds = CGRectMake(0.0, 0.0, (CGFloat)width, (CGFloat)height);
    SEL videoModuleSel = NSSelectorFromString(@"videoModule");
    SEL is360ViewerSel = NSSelectorFromString(@"is360Viewer");
    SEL sequenceCameraModeSel = NSSelectorFromString(@"sequenceCameraMode");
    SEL setSequenceCameraModeSel = NSSelectorFromString(@"setSequenceCameraMode:");
    SEL setSequenceBoundsSel = NSSelectorFromString(@"setSequenceBounds:");
    SEL sequenceFormatChangedSel = NSSelectorFromString(@"_sequenceFormatChanged:");
    SEL playerViewBoundsSel = NSSelectorFromString(@"playerViewBounds");
    SEL playerViewSel = NSSelectorFromString(@"playerView");
    SEL performPlayerUpdateForOSCSel = NSSelectorFromString(@"performPlayerUpdateForOSC");

    for (id playerModule in (NSArray *)playerModules) {
        NSMutableDictionary *entry = [@{
            @"playerClass": NSStringFromClass([playerModule class]) ?: @"",
        } mutableCopy];

        @try {
            id videoModule = ([playerModule respondsToSelector:videoModuleSel])
                ? ((id (*)(id, SEL))objc_msgSend)(playerModule, videoModuleSel)
                : nil;
            if (!videoModule) {
                entry[@"status"] = @"noVideoModule";
                [players addObject:entry];
                continue;
            }

            BOOL is360Viewer = [videoModule respondsToSelector:is360ViewerSel]
                ? ((BOOL (*)(id, SEL))objc_msgSend)(videoModule, is360ViewerSel)
                : NO;
            entry[@"videoClass"] = NSStringFromClass([videoModule class]) ?: @"";
            entry[@"is360Viewer"] = @(is360Viewer);

            if ([videoModule respondsToSelector:setSequenceCameraModeSel]) {
                int cameraMode = is360Viewer ? 1 : 0;
                ((void (*)(id, SEL, int))objc_msgSend)(videoModule, setSequenceCameraModeSel, cameraMode);
                entry[@"targetCameraMode"] = @(cameraMode);
            }

            if ([videoModule respondsToSelector:setSequenceBoundsSel]) {
                CGRect targetBounds = rectangularBounds;
                if (is360Viewer) {
                    BOOL haveViewportBounds = NO;
                    if ([videoModule respondsToSelector:playerViewBoundsSel]) {
                        @try {
                            targetBounds = ((CGRect (*)(id, SEL))SKIP_STRET_MSG)(videoModule, playerViewBoundsSel);
                            haveViewportBounds = targetBounds.size.width > 1.0 && targetBounds.size.height > 1.0;
                        } @catch (__unused NSException *exception) {
                            haveViewportBounds = NO;
                        }
                    }
                    if (!haveViewportBounds) {
                        id playerView = ([videoModule respondsToSelector:playerViewSel])
                            ? ((id (*)(id, SEL))objc_msgSend)(videoModule, playerViewSel)
                            : nil;
                        if ([playerView isKindOfClass:[NSView class]]) {
                            targetBounds = [(NSView *)playerView bounds];
                            haveViewportBounds = targetBounds.size.width > 1.0 && targetBounds.size.height > 1.0;
                        }
                    }
                    if (!haveViewportBounds) {
                        targetBounds = CGRectMake(0.0, 0.0, 1920.0, 1080.0);
                    }
                }

                ((void (*)(id, SEL, CGRect))objc_msgSend)(videoModule, setSequenceBoundsSel, targetBounds);
                entry[@"targetSequenceBounds"] = @{
                    @"x": @(targetBounds.origin.x),
                    @"y": @(targetBounds.origin.y),
                    @"width": @(targetBounds.size.width),
                    @"height": @(targetBounds.size.height),
                };
            }

            if ([videoModule respondsToSelector:sequenceFormatChangedSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(videoModule, sequenceFormatChangedSel, nil);
            }
            if (is360Viewer && [videoModule respondsToSelector:performPlayerUpdateForOSCSel]) {
                ((void (*)(id, SEL))objc_msgSend)(videoModule, performPlayerUpdateForOSCSel);
            }

            if ([videoModule respondsToSelector:sequenceCameraModeSel]) {
                int finalCameraMode = ((int (*)(id, SEL))objc_msgSend)(videoModule, sequenceCameraModeSel);
                entry[@"sequenceCameraMode"] = @(finalCameraMode);
            }
            entry[@"status"] = @"ok";
        } @catch (NSException *exception) {
            entry[@"status"] = @"error";
            entry[@"error"] = exception.reason ?: exception.name ?: @"unknown error";
        }

        [players addObject:entry];
    }

    return @{
        @"status": @"ok",
        @"rectangularWidth": @(width),
        @"rectangularHeight": @(height),
        @"players": players,
    };
}

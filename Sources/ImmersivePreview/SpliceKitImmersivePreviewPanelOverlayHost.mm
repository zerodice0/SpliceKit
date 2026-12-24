//
//  SpliceKitImmersivePreviewPanelOverlayHost.mm
//  Attaches the immersive preview overlay to the player view and synchronizes it with the panel.
//

#import "SpliceKitImmersivePreviewPanelInternal.h"

static NSView *SKIPFindLargestPlayerView(void) {
    Class playerViewClass = objc_getClass("FFPlayerView");
    if (!playerViewClass) return nil;

    NSWindow *mainWindow = NSApp.mainWindow;
    if (!mainWindow) {
        for (NSWindow *window in NSApp.windows) {
            if (!window.isVisible || !window.contentView) continue;
            if (!mainWindow || (window.frame.size.width * window.frame.size.height >
                                mainWindow.frame.size.width * mainWindow.frame.size.height)) {
                mainWindow = window;
            }
        }
    }
    if (!mainWindow.contentView) return nil;

    NSView *largestPlayerView = nil;
    CGFloat largestArea = 0.0;
    NSMutableArray<NSView *> *queue = [NSMutableArray arrayWithObject:mainWindow.contentView];
    while (queue.count > 0) {
        NSView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (!view) continue;
        if ([view isKindOfClass:playerViewClass]) {
            CGFloat area = view.bounds.size.width * view.bounds.size.height;
            if (area > largestArea) {
                largestArea = area;
                largestPlayerView = view;
            }
        }
        NSArray<NSView *> *subviews = view.subviews;
        if (subviews.count > 0) [queue addObjectsFromArray:subviews];
    }
    return largestPlayerView;
}

@implementation SKIPImmersiveViewerOverlayHost

+ (instancetype)sharedHost {
    static SKIPImmersiveViewerOverlayHost *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (BOOL)isVisible {
    return self.overlayView.superview != nil;
}

- (void)hide {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self hide]; });
        return;
    }

    [NSLayoutConstraint deactivateConstraints:self.overlayConstraints ?: @[]];
    self.overlayConstraints = nil;
    [self.previewView waitForInFlightRendering];
    [self.previewView clearRenderer];
    [self.overlayView removeFromSuperview];
    self.attachedPlayerView = nil;
    [[SpliceKitImmersivePreviewPanel sharedPanel] updateTimelineSyncTimer];
}

- (void)closeClicked:(id)sender {
    [self hide];
}

- (void)ensureOverlayAttachedToPlayerView:(NSView *)playerView {
    if (!playerView) return;
    if (self.overlayView.superview == playerView) return;

    [NSLayoutConstraint deactivateConstraints:self.overlayConstraints ?: @[]];
    self.overlayConstraints = nil;
    [self.overlayView removeFromSuperview];
    self.attachedPlayerView = playerView;

    if (!self.overlayView) {
        NSView *overlayView = [[NSView alloc] initWithFrame:NSZeroRect];
        overlayView.translatesAutoresizingMaskIntoConstraints = NO;
        overlayView.wantsLayer = YES;
        overlayView.layer.backgroundColor = NSColor.blackColor.CGColor;
        overlayView.layer.cornerRadius = 6.0;
        overlayView.layer.masksToBounds = YES;
        self.overlayView = overlayView;

        SKIPInteractiveImageView *previewView = [[SKIPInteractiveImageView alloc] initWithFrame:NSZeroRect];
        previewView.translatesAutoresizingMaskIntoConstraints = NO;
        __weak SKIPImmersiveViewerOverlayHost *weakSelf = self;
        previewView.dragHandler = ^(NSPoint delta, BOOL ended) {
            (void)weakSelf;
            SpliceKitImmersivePreviewPanel *backend = [SpliceKitImmersivePreviewPanel sharedPanel];
            [backend previewDraggedByDelta:delta ended:ended];
        };
        previewView.scrollHandler = ^(CGFloat deltaY) {
            (void)weakSelf;
            SpliceKitImmersivePreviewPanel *backend = [SpliceKitImmersivePreviewPanel sharedPanel];
            [backend previewScrolledByDeltaY:deltaY];
        };
        previewView.toolTip = @"Drag to look around. Scroll to change field of view.";
        self.previewView = previewView;
        [overlayView addSubview:previewView];

        NSTextField *badgeLabel = [NSTextField labelWithString:@"SpliceKit Immersive Viewer"];
        badgeLabel.translatesAutoresizingMaskIntoConstraints = NO;
        badgeLabel.font = [NSFont boldSystemFontOfSize:12.0];
        badgeLabel.textColor = NSColor.whiteColor;
        badgeLabel.drawsBackground = YES;
        badgeLabel.backgroundColor = [NSColor colorWithWhite:0.0 alpha:0.55];
        badgeLabel.bordered = NO;
        badgeLabel.bezeled = NO;
        self.badgeLabel = badgeLabel;
        [overlayView addSubview:badgeLabel];

        NSButton *closeButton = [NSButton buttonWithTitle:@"Close"
                                                   target:self
                                                   action:@selector(closeClicked:)];
        closeButton.translatesAutoresizingMaskIntoConstraints = NO;
        closeButton.bezelStyle = NSBezelStyleRounded;
        self.closeButton = closeButton;
        [overlayView addSubview:closeButton];

        [NSLayoutConstraint activateConstraints:@[
            [previewView.topAnchor constraintEqualToAnchor:overlayView.topAnchor],
            [previewView.leadingAnchor constraintEqualToAnchor:overlayView.leadingAnchor],
            [previewView.trailingAnchor constraintEqualToAnchor:overlayView.trailingAnchor],
            [previewView.bottomAnchor constraintEqualToAnchor:overlayView.bottomAnchor],

            [badgeLabel.topAnchor constraintEqualToAnchor:overlayView.topAnchor constant:12.0],
            [badgeLabel.leadingAnchor constraintEqualToAnchor:overlayView.leadingAnchor constant:12.0],

            [closeButton.topAnchor constraintEqualToAnchor:overlayView.topAnchor constant:8.0],
            [closeButton.trailingAnchor constraintEqualToAnchor:overlayView.trailingAnchor constant:-8.0],
        ]];
    }

    [playerView addSubview:self.overlayView positioned:NSWindowAbove relativeTo:nil];
    self.overlayConstraints = @[
        [self.overlayView.topAnchor constraintEqualToAnchor:playerView.topAnchor],
        [self.overlayView.leadingAnchor constraintEqualToAnchor:playerView.leadingAnchor],
        [self.overlayView.trailingAnchor constraintEqualToAnchor:playerView.trailingAnchor],
        [self.overlayView.bottomAnchor constraintEqualToAnchor:playerView.bottomAnchor],
    ];
    [NSLayoutConstraint activateConstraints:self.overlayConstraints];
}

- (void)syncImageFromBackend {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self syncImageFromBackend]; });
        return;
    }

    SpliceKitImmersivePreviewPanel *backend = [SpliceKitImmersivePreviewPanel sharedPanel];
    if (self.previewView.rendererReady) {
        [self.previewView syncFromBackend];
    } else {
        self.previewView.image = backend.lastRenderedImage;
    }

    NSDictionary *snapshot = backend.lastRenderedSnapshot ?: [backend statusSnapshot];
    NSString *path = [snapshot[@"path"] isKindOfClass:[NSString class]] ? snapshot[@"path"] : @"";
    NSString *eyeMode = [snapshot[@"eyeMode"] isKindOfClass:[NSString class]] ? snapshot[@"eyeMode"] : @"hero";
    NSString *viewMode = [snapshot[@"viewMode"] isKindOfClass:[NSString class]] ? snapshot[@"viewMode"] : @"viewport";
    NSNumber *frameIndex = [snapshot[@"frameIndex"] respondsToSelector:@selector(integerValue)] ? snapshot[@"frameIndex"] : @0;
    self.badgeLabel.stringValue = [NSString stringWithFormat:@"SpliceKit Immersive | %@ | %@ | frame %@%@",
                                   eyeMode,
                                   viewMode,
                                   frameIndex,
                                   path.lastPathComponent.length > 0 ? [NSString stringWithFormat:@" | %@", path.lastPathComponent] : @""];
}

- (NSDictionary *)rendererPerformanceSnapshot {
    return [self.previewView rendererPerformanceSnapshot] ?: @{};
}

- (BOOL)showForCurrentSelection:(NSError **)error {
    if (![NSThread isMainThread]) {
        __block BOOL ok = NO;
        __block NSError *mainError = nil;
        SpliceKit_executeOnMainThread(^{
            ok = [self showForCurrentSelection:&mainError];
        });
        if (!ok && error) *error = mainError;
        return ok;
    }

    SpliceKitImmersivePreviewPanel *backend = [SpliceKitImmersivePreviewPanel sharedPanel];
    NSString *selectedPath = SpliceKit_copyTimelineClipPathNearPlayhead();
    if (selectedPath.length == 0) {
        if (error) *error = SKIPImmersivePreviewError(-31, @"No immersive BRAW clip is selected near the playhead");
        return NO;
    }

    NSView *playerView = SKIPFindLargestPlayerView();
    if (!playerView) {
        if (error) *error = SKIPImmersivePreviewError(-30, @"Could not find the active FCP viewer");
        return NO;
    }

    [backend setupPanelIfNeeded];
    [self ensureOverlayAttachedToPlayerView:playerView];
    [backend updateTimelineSyncTimer];
    [backend setMessage:@"Loading immersive viewer..."];

    __weak SKIPImmersiveViewerOverlayHost *weakSelf = self;
    void (^finishShow)(BOOL, NSError *) = ^(BOOL ok, NSError *loadError) {
        SKIPImmersiveViewerOverlayHost *strongSelf = weakSelf;
        if (!strongSelf) return;

        if (!ok) {
            [backend setMessage:loadError.localizedDescription ?: @"Failed to load immersive viewer clip."];
            return;
        }
        if (![[backend currentViewMode] isEqualToString:@"viewport"]) {
            [backend setViewModeIdentifier:@"viewport"];
        }
        if ([backend currentEyeMode].length == 0) {
            [backend setEyeModeIdentifier:@"hero"];
        }

        NSError *refreshError = nil;
        BOOL refreshOK = [backend requestPreviewRenderInteractive:NO error:&refreshError];
        [backend setMessage:refreshOK ? @"" : (refreshError.localizedDescription ?: @"Unable to refresh immersive viewer.")];
        [strongSelf syncImageFromBackend];
    };

    if (![backend.selectedPath isEqualToString:selectedPath]) {
        [backend loadClipAtPathAsync:selectedPath completion:finishShow];
        return YES;
    }

    finishShow(YES, nil);
    return YES;
}

- (BOOL)showLoadedClip:(NSError **)error {
    if (![NSThread isMainThread]) {
        __block BOOL ok = NO;
        __block NSError *mainError = nil;
        SpliceKit_executeOnMainThread(^{
            ok = [self showLoadedClip:&mainError];
        });
        if (!ok && error) *error = mainError;
        return ok;
    }

    SpliceKitImmersivePreviewPanel *backend = [SpliceKitImmersivePreviewPanel sharedPanel];
    if (backend.selectedPath.length == 0) {
        if (error) *error = SKIPImmersivePreviewError(-32, @"No immersive BRAW clip is loaded");
        return NO;
    }

    NSView *playerView = SKIPFindLargestPlayerView();
    if (!playerView) {
        if (error) *error = SKIPImmersivePreviewError(-30, @"Could not find the active FCP viewer");
        return NO;
    }

    [backend setupPanelIfNeeded];
    [self ensureOverlayAttachedToPlayerView:playerView];
    [backend updateTimelineSyncTimer];
    [backend setMessage:@"Loading immersive viewer..."];

    NSError *renderError = nil;
    BOOL renderOK = [backend requestPreviewRenderInteractive:NO error:&renderError];
    if (!renderOK) {
        [backend setMessage:renderError.localizedDescription ?: @"Failed to render immersive viewer clip."];
        if (error) *error = renderError;
        return NO;
    }

    [self syncImageFromBackend];
    [backend setMessage:@"Immersive viewer ready"];
    return YES;
}

@end

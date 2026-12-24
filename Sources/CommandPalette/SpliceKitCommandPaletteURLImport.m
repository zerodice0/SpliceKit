//
//  SpliceKitCommandPaletteURLImport.m
//  Prompts for video URLs and manages progress and cancellation for imports. Also
//  provides the shared processing HUD and alerts.
//

#import "SpliceKitCommandPaletteInternal.h"

@implementation SpliceKitCommandPalette (URLImport)

#pragma mark - Processing HUD
- (NSPanel *)showProcessingHUD:(NSString *)message {
    __block NSPanel *hud = nil;
    if ([NSThread isMainThread]) {
        hud = [self _createProcessingHUD:message];
    } else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            hud = [self _createProcessingHUD:message];
        });
    }
    return hud;
}

- (NSPanel *)_createProcessingHUD:(NSString *)message {
    NSPanel *hud = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 520, 118)
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskFullSizeContentView)
        backing:NSBackingStoreBuffered defer:NO];
    hud.title = @"";
    hud.titleVisibility = NSWindowTitleHidden;
    hud.titlebarAppearsTransparent = YES;
    hud.level = NSFloatingWindowLevel;
    hud.backgroundColor = [NSColor clearColor];
    hud.movableByWindowBackground = YES;
    hud.releasedWhenClosed = NO;
    [hud center];

    NSVisualEffectView *bg = [[NSVisualEffectView alloc] initWithFrame:hud.contentView.bounds];
    bg.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    bg.material = NSVisualEffectMaterialHUDWindow;
    bg.state = NSVisualEffectStateActive;
    bg.wantsLayer = YES;
    bg.layer.cornerRadius = 12;
    bg.layer.masksToBounds = YES;
    [hud.contentView addSubview:bg];

    NSProgressIndicator *spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 50, 24, 24)];
    spinner.style = NSProgressIndicatorStyleSpinning;
    spinner.controlSize = NSControlSizeRegular;
    [spinner startAnimation:nil];
    [bg addSubview:spinner];

    NSTextField *label = [NSTextField wrappingLabelWithString:message ?: @"Working..."];
    label.frame = NSMakeRect(52, 42, 446, 40);
    label.alignment = NSTextAlignmentLeft;
    label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    label.textColor = [NSColor labelColor];
    label.maximumNumberOfLines = 2;
    label.lineBreakMode = NSLineBreakByWordWrapping;
    [bg addSubview:label];
    objc_setAssociatedObject(hud, "processingLabel", label, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    [hud makeKeyAndOrderFront:nil];
    return hud;
}

- (void)updateProcessingHUD:(NSPanel *)hud message:(NSString *)message {
    if (!hud) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSTextField *label = objc_getAssociatedObject(hud, "processingLabel");
        if (label) {
            label.stringValue = message ?: @"Working...";
            [label sizeToFit];
            NSRect frame = label.frame;
            frame.origin.x = 52;
            frame.size.width = 446;
            frame.size.height = MIN(MAX(frame.size.height, 20), 40);
            frame.origin.y = 62 - frame.size.height / 2.0;
            label.frame = frame;
        }
    });
}

- (void)attachURLImportCancelButtonToHUD:(NSPanel *)hud jobID:(NSString *)jobID {
    if (!hud || jobID.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (objc_getAssociatedObject(hud, "urlImportCancelButton")) return;

        NSVisualEffectView *bg = hud.contentView.subviews.firstObject;
        if (![bg isKindOfClass:[NSVisualEffectView class]]) return;

        objc_setAssociatedObject(hud, "urlImportJobID", jobID, OBJC_ASSOCIATION_COPY_NONATOMIC);

        NSButton *cancelButton = [NSButton buttonWithTitle:@"Cancel Import"
                                                    target:self
                                                    action:@selector(handleURLImportCancelButton:)];
        cancelButton.frame = NSMakeRect(388, 14, 112, 30);
        cancelButton.bezelStyle = NSBezelStyleRounded;
        [bg addSubview:cancelButton];
        objc_setAssociatedObject(hud, "urlImportCancelButton", cancelButton, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    });
}

- (void)handleURLImportCancelButton:(NSButton *)sender {
    NSPanel *hud = (NSPanel *)sender.window;
    NSString *jobID = objc_getAssociatedObject(hud, "urlImportJobID");
    if (jobID.length == 0) return;

    NSDictionary *cancelResult = SpliceKitURLImport_cancel(@{@"job_id": jobID});
    sender.enabled = NO;
    NSString *message = [cancelResult[@"state"] isEqualToString:@"cancelled"]
        ? @"Cancelling URL import..."
        : @"Cancel request sent...";
    [self updateProcessingHUD:hud message:message];
}

- (void)dismissProcessingHUD:(NSPanel *)hud {
    if (!hud) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [hud close];
    });
}

- (void)showSimpleAlertWithTitle:(NSString *)title message:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = title ?: @"SpliceKit";
        alert.informativeText = message ?: @"";
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
    });
}

- (NSString *)selectedURLImportModeForToggle:(NSButton *)timelineToggle
                                       popup:(NSPopUpButton *)popup {
    if (timelineToggle.state != NSControlStateValueOn) {
        return @"import_only";
    }
    switch (popup.indexOfSelectedItem) {
        case 1: return @"insert_at_timeline_start";
        case 2: return @"append_to_timeline";
        default: return @"insert_at_playhead";
    }
}

- (void)syncURLImportTimelineControls:(NSButton *)timelineToggle {
    NSTextField *label = objc_getAssociatedObject(timelineToggle, "urlImportTimelineLabel");
    NSPopUpButton *popup = objc_getAssociatedObject(timelineToggle, "urlImportTimelinePopup");
    BOOL enabled = (timelineToggle.state == NSControlStateValueOn);
    popup.enabled = enabled;
    label.enabled = enabled;
    label.textColor = enabled ? [NSColor labelColor] : [NSColor secondaryLabelColor];
}

- (void)handleURLImportTimelineToggle:(NSButton *)sender {
    [self syncURLImportTimelineControls:sender];
}

- (void)showURLImportPromptWithDefaultMode:(NSString *)defaultMode {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL defaultsToTimeline = ![defaultMode isEqualToString:@"import_only"];
        NSString *promptTitle = defaultsToTimeline
            ? @"Import URL to Timeline"
            : @"Import URL to Library";
        NSString *primaryButtonTitle = defaultsToTimeline
            ? @"Add to Timeline"
            : @"Import to Library";
        NSString *failureTitle = defaultsToTimeline
            ? @"Import URL to Timeline Failed"
            : @"Import URL to Library Failed";
        NSString *emptyMessage = defaultsToTimeline
            ? @"Paste a video URL to add to the timeline."
            : @"Paste a video URL to import into the library.";

        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = promptTitle;
        alert.informativeText = defaultsToTimeline
            ? @"Paste a YouTube, Vimeo, or direct media URL. SpliceKit will download it, import it into Final Cut Pro, then place it in the active timeline using the selected placement."
            : @"Paste a YouTube, Vimeo, or direct media URL. SpliceKit will download it, convert it if needed, and import it into Final Cut Pro.";
        [alert addButtonWithTitle:primaryButtonTitle];
        [alert addButtonWithTitle:@"Cancel"];

        NSView *accessory = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 420, 212)];

        NSButton *qualityToggle = [[NSButton alloc] initWithFrame:NSMakeRect(0, 188, 420, 20)];
        [qualityToggle setButtonType:NSButtonTypeSwitch];
        qualityToggle.title = @"Highest Quality (larger files, may require VP9/AV1 remux)";
        qualityToggle.state = NSControlStateValueOff;
        qualityToggle.toolTip = @"YouTube caps progressive mp4 at 720p. Enable this to fetch the highest available resolution (1080p, 1440p, or 4K) by downloading separate video + audio streams and merging.";
        [accessory addSubview:qualityToggle];

        NSTextField *urlLabel = [NSTextField labelWithString:@"URL"];
        urlLabel.frame = NSMakeRect(0, 160, 80, 20);
        [accessory addSubview:urlLabel];

        NSScrollView *urlScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 108, 420, 48)];
        urlScroll.hasVerticalScroller = YES;
        urlScroll.hasHorizontalScroller = NO;
        urlScroll.borderType = NSBezelBorder;
        urlScroll.autohidesScrollers = YES;

        NSTextView *urlField = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 420, 48)];
        urlField.minSize = NSMakeSize(0, 48);
        urlField.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
        urlField.verticallyResizable = YES;
        urlField.horizontallyResizable = NO;
        urlField.automaticQuoteSubstitutionEnabled = NO;
        urlField.automaticDashSubstitutionEnabled = NO;
        urlField.automaticTextReplacementEnabled = NO;
        urlField.font = [NSFont systemFontOfSize:13];
        urlField.string = @"";
        urlScroll.documentView = urlField;
        [accessory addSubview:urlScroll];

        NSTextField *urlHint = [NSTextField labelWithString:@"Paste a full YouTube, Vimeo, or direct video URL"];
        urlHint.frame = NSMakeRect(2, 90, 320, 14);
        urlHint.font = [NSFont systemFontOfSize:11];
        urlHint.textColor = [NSColor secondaryLabelColor];
        [accessory addSubview:urlHint];

        NSButton *timelineToggle = [[NSButton alloc] initWithFrame:NSMakeRect(0, 62, 260, 20)];
        [timelineToggle setButtonType:NSButtonTypeSwitch];
        timelineToggle.title = defaultsToTimeline
            ? @"Place in active timeline"
            : @"Also place in active timeline";
        timelineToggle.target = self;
        timelineToggle.action = @selector(handleURLImportTimelineToggle:);
        timelineToggle.state = defaultsToTimeline
            ? NSControlStateValueOn
            : NSControlStateValueOff;
        [accessory addSubview:timelineToggle];

        NSTextField *placementLabel = [NSTextField labelWithString:@"Timeline Placement"];
        placementLabel.frame = NSMakeRect(0, 34, 140, 20);
        [accessory addSubview:placementLabel];

        NSPopUpButton *modePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 8, 188, 26) pullsDown:NO];
        [modePopup addItemsWithTitles:@[@"At Current Playhead", @"At Timeline Start", @"Append to Timeline End"]];
        if ([defaultMode isEqualToString:@"append_to_timeline"]) {
            [modePopup selectItemAtIndex:2];
        } else if ([defaultMode isEqualToString:@"insert_at_timeline_start"]) {
            [modePopup selectItemAtIndex:1];
        } else {
            [modePopup selectItemAtIndex:0];
        }
        [accessory addSubview:modePopup];
        objc_setAssociatedObject(timelineToggle, "urlImportTimelineLabel", placementLabel, OBJC_ASSOCIATION_ASSIGN);
        objc_setAssociatedObject(timelineToggle, "urlImportTimelinePopup", modePopup, OBJC_ASSOCIATION_ASSIGN);
        [self syncURLImportTimelineControls:timelineToggle];

        NSTextField *titleLabel = [NSTextField labelWithString:@"Title Override"];
        titleLabel.frame = NSMakeRect(198, 34, 100, 20);
        [accessory addSubview:titleLabel];

        NSTextField *titleField = [[NSTextField alloc] initWithFrame:NSMakeRect(198, 8, 222, 24)];
        titleField.placeholderString = @"Optional clip name";
        [accessory addSubview:titleField];

        alert.accessoryView = accessory;

        NSInteger response = [alert runModal];
        if (response != NSAlertFirstButtonReturn) return;

        NSString *url = [urlField.string stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (url.length == 0) {
            [self showSimpleAlertWithTitle:promptTitle message:emptyMessage];
            return;
        }

        NSMutableDictionary *params = [NSMutableDictionary dictionary];
        params[@"url"] = url;
        params[@"mode"] = [self selectedURLImportModeForToggle:timelineToggle popup:modePopup];
        params[@"highest_quality"] = @(qualityToggle.state == NSControlStateValueOn);
        NSString *title = [titleField.stringValue stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (title.length > 0) params[@"title"] = title;

        NSPanel *hud = [self showProcessingHUD:(defaultsToTimeline
            ? @"Starting timeline URL import..."
            : @"Starting library URL import...")];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSDictionary *start = SpliceKitURLImport_start(params);
            if (start[@"error"]) {
                [self dismissProcessingHUD:hud];
                [self showSimpleAlertWithTitle:failureTitle message:start[@"error"]];
                return;
            }

            NSString *jobID = start[@"job_id"];
            if (jobID.length == 0) {
                [self dismissProcessingHUD:hud];
                [self showSimpleAlertWithTitle:failureTitle
                                       message:@"The URL import job did not return a valid job ID."];
                return;
            }
            [self attachURLImportCancelButtonToHUD:hud jobID:jobID];

            dispatch_async(dispatch_get_main_queue(), ^{
                __block dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                    dispatch_get_main_queue());
                dispatch_source_set_timer(timer,
                    dispatch_time(DISPATCH_TIME_NOW, 0),
                    (uint64_t)(0.35 * NSEC_PER_SEC),
                    (uint64_t)(0.05 * NSEC_PER_SEC));

                dispatch_source_set_event_handler(timer, ^{
                    NSDictionary *status = SpliceKitURLImport_status(@{@"job_id": jobID});
                    NSString *state = status[@"state"] ?: @"";
                    NSString *message = status[@"message"] ?: @"Working...";
                    double progress = [status[@"progress"] doubleValue];
                    NSString *hudMessage = message;
                    if (progress > 0.0 && progress < 1.0 && ![message containsString:@"%"]) {
                        hudMessage = [NSString stringWithFormat:@"%@ %.0f%%", message, progress * 100.0];
                    }
                    [self updateProcessingHUD:hud message:hudMessage];

                    BOOL finished = [state isEqualToString:@"completed"] ||
                                    [state isEqualToString:@"failed"] ||
                                    [state isEqualToString:@"cancelled"];
                    if (!finished) return;

                    dispatch_source_cancel(timer);
                    timer = nil;
                    [self dismissProcessingHUD:hud];

                    BOOL completed = [state isEqualToString:@"completed"];
                    NSString *statusError = [status[@"error"] isKindOfClass:[NSString class]]
                        ? status[@"error"] : @"";
                    BOOL hasWarning = completed && statusError.length > 0;

                    if (completed && !hasWarning) {
                        SpliceKit_log(@"[URLImport] %@", status[@"message"] ?: @"URL import finished.");
                        return;
                    }

                    NSMutableString *summary = [NSMutableString stringWithString:
                        status[@"message"] ?: @"URL import finished."];
                    NSString *targetEvent = status[@"target_event"];
                    NSString *finalPath = [status[@"normalized_path"] length] > 0
                        ? status[@"normalized_path"] : status[@"download_path"];
                    if (targetEvent.length > 0) {
                        [summary appendFormat:@"\n\nEvent: %@", targetEvent];
                    }
                    if (finalPath.length > 0 && !completed) {
                        [summary appendFormat:@"\nPath: %@", finalPath];
                    }
                    if (statusError.length > 0) {
                        [summary appendFormat:@"\n\nDetail: %@", statusError];
                    }

                    NSString *titleText = completed ? @"URL Imported With Warning" : @"Import From URL Failed";
                    [self showSimpleAlertWithTitle:titleText message:summary];
                });

                dispatch_resume(timer);
            });
        });
    });
}

@end

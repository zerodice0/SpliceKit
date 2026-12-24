//
//  SpliceKitCommandPaletteOptions.m
//  Displays bridge, silence removal, and scene detection options and runs the chosen actions.
//

#import "SpliceKitCommandPaletteInternal.h"

#if defined(__x86_64__)
#define STRET_MSG objc_msgSend_stret
#else
#define STRET_MSG objc_msgSend
#endif

@implementation SpliceKitCommandPalette (Options)

#pragma mark - Remove Silences
- (NSString *)findSilenceDetector {
    NSFileManager *fm = [NSFileManager defaultManager];

    // 1. Inside the FCP framework bundle (deployed by patcher)
    NSString *buildDir = [[[NSBundle mainBundle] bundlePath]
        stringByAppendingPathComponent:@"Contents/Frameworks/SpliceKit.framework/Versions/A/Resources"];
    NSString *builtPath = [buildDir stringByAppendingPathComponent:@"silence-detector"];
    if ([fm isExecutableFileAtPath:builtPath]) return builtPath;

    // 2. Common deploy directories
    NSString *home = NSHomeDirectory();
    NSArray *paths = @[
        [home stringByAppendingPathComponent:@"Applications/SpliceKit/tools/silence-detector"],
        [home stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/tools/silence-detector"],
        [home stringByAppendingPathComponent:@"Library/Caches/SpliceKit/build/silence-detector"],
    ];
    for (NSString *p in paths) {
        if ([fm isExecutableFileAtPath:p]) return p;
    }
    return nil;
}

- (void)showSilenceOptionsPanel {
    dispatch_async(dispatch_get_main_queue(), ^{
        // Build options panel
        NSPanel *opts = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 380, 320)
            styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
            backing:NSBackingStoreBuffered defer:NO];
        opts.title = @"Remove Silences";
        [opts center];

        NSView *v = opts.contentView;
        CGFloat y = 280;

        // --- Threshold ---
        NSTextField *threshLabel = [NSTextField labelWithString:@"Threshold (dB):"];
        threshLabel.frame = NSMakeRect(20, y, 140, 20);
        [v addSubview:threshLabel];

        NSPopUpButton *threshPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(165, y - 2, 190, 26) pullsDown:NO];
        [threshPop addItemsWithTitles:@[@"Auto (adaptive)", @"-35 dB (aggressive)", @"-40 dB", @"-44 dB", @"-48 dB (conservative)", @"-52 dB (very conservative)"]];
        [threshPop selectItemAtIndex:0];
        [v addSubview:threshPop];

        // --- Min silence duration ---
        y -= 40;
        NSTextField *durLabel = [NSTextField labelWithString:@"Min silence duration:"];
        durLabel.frame = NSMakeRect(20, y, 140, 20);
        [v addSubview:durLabel];

        NSPopUpButton *durPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(165, y - 2, 190, 26) pullsDown:NO];
        [durPop addItemsWithTitles:@[@"0.2s (catch short pauses)", @"0.3s", @"0.5s (default)", @"0.75s", @"1.0s (only long gaps)"]];
        [durPop selectItemAtIndex:1];
        [v addSubview:durPop];

        // --- Padding ---
        y -= 40;
        NSTextField *padLabel = [NSTextField labelWithString:@"Padding:"];
        padLabel.frame = NSMakeRect(20, y, 140, 20);
        [v addSubview:padLabel];

        NSPopUpButton *padPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(165, y - 2, 190, 26) pullsDown:NO];
        [padPop addItemsWithTitles:@[@"0.0s (tight cuts)", @"0.05s", @"0.08s (default)", @"0.1s", @"0.15s (safe)"]];
        [padPop selectItemAtIndex:2];
        [v addSubview:padPop];

        // --- Description ---
        y -= 50;
        NSTextField *desc = [NSTextField wrappingLabelWithString:
            @"Threshold: How quiet audio must be to count as silence. "
            @"Lower values = less aggressive. \"Auto\" analyzes the clip's audio profile.\n\n"
            @"Min duration: Silences shorter than this are ignored.\n\n"
            @"Padding: Audio kept before/after each cut to avoid clipping words."];
        desc.frame = NSMakeRect(20, 60, 340, 120);
        desc.font = [NSFont systemFontOfSize:11];
        desc.textColor = [NSColor secondaryLabelColor];
        [v addSubview:desc];

        // --- Buttons ---
        NSButton *cancelBtn = [NSButton buttonWithTitle:@"Cancel" target:nil action:nil];
        cancelBtn.frame = NSMakeRect(180, 15, 80, 32);
        cancelBtn.bezelStyle = NSBezelStyleRounded;
        [v addSubview:cancelBtn];

        NSButton *runBtn = [NSButton buttonWithTitle:@"Remove" target:nil action:nil];
        runBtn.frame = NSMakeRect(270, 15, 90, 32);
        runBtn.bezelStyle = NSBezelStyleRounded;
        runBtn.keyEquivalent = @"\r";
        [v addSubview:runBtn];

        // Run modal
        __block BOOL didRun = NO;
        cancelBtn.target = opts;
        cancelBtn.action = @selector(close);

        runBtn.target = self;
        runBtn.action = @selector(_silenceOptionsRun:);
        objc_setAssociatedObject(runBtn, "panel", opts, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(runBtn, "threshPop", threshPop, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(runBtn, "durPop", durPop, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(runBtn, "padPop", padPop, OBJC_ASSOCIATION_RETAIN);

        [opts makeKeyAndOrderFront:nil];
    });
}

- (void)_silenceOptionsRun:(NSButton *)sender {
    NSPanel *panel = objc_getAssociatedObject(sender, "panel");
    NSPopUpButton *threshPop = objc_getAssociatedObject(sender, "threshPop");
    NSPopUpButton *durPop = objc_getAssociatedObject(sender, "durPop");
    NSPopUpButton *padPop = objc_getAssociatedObject(sender, "padPop");

    // Parse threshold
    NSString *threshold = @"auto";
    NSArray *threshVals = @[@"auto", @"-35", @"-40", @"-44", @"-48", @"-52"];
    threshold = threshVals[threshPop.indexOfSelectedItem];

    // Parse min duration
    NSArray *durVals = @[@0.2, @0.3, @0.5, @0.75, @1.0];
    double minDur = [durVals[durPop.indexOfSelectedItem] doubleValue];

    // Parse padding
    NSArray *padVals = @[@0.0, @0.05, @0.08, @0.1, @0.15];
    double pad = [padVals[padPop.indexOfSelectedItem] doubleValue];

    [panel close];
    [self performRemoveSilencesWithThreshold:threshold minDuration:minDur padding:pad];
}

- (void)performRemoveSilencesWithThreshold:(NSString *)threshold minDuration:(double)minDuration padding:(double)padding {
    NSPanel *hud = [self showProcessingHUD:@"Analyzing audio for silences..."];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSString *detector = [self findSilenceDetector];
            if (!detector) {
                [self dismissProcessingHUD:hud];
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSAlert *a = [[NSAlert alloc] init];
                    a.messageText = @"Silence Detector Not Found";
                    a.informativeText = @"Re-run the SpliceKit patcher to install tools, or build from source with 'make tools'.";
                    a.alertStyle = NSAlertStyleWarning;
                    [a runModal];
                });
                return;
            }

            NSMutableArray<NSDictionary *> *clips = [NSMutableArray array];
            __block id timeline = nil, root = nil;
            __block NSUInteger itemCount = 0;
            SpliceKit_executeOnMainThread(^{
                timeline = SpliceKit_getActiveTimelineModule();
                if (!timeline) return;
                id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
                root = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
                SEL editableSel = @selector(effectiveRangeOfObjectClippedByTransitions:);
                if (![root respondsToSelector:editableSel] || ![root respondsToSelector:@selector(containedItems)]) return;
                NSArray *items = ((id (*)(id, SEL))objc_msgSend)(root, @selector(containedItems));
                itemCount = items.count;
                for (id item in items) {
                    @try {
                        if (((BOOL (*)(id, SEL))objc_msgSend)(item, @selector(isTransition))) continue;
                        if ([item respondsToSelector:@selector(anchoredLane)] &&
                            ((long long (*)(id, SEL))objc_msgSend)(item, @selector(anchoredLane)) != 0) continue;

                        id mediaObj = item;
                        if ([NSStringFromClass([item class]) containsString:@"Collection"]) {
                            NSArray *children = [item valueForKey:@"containedItems"];
                            if ([children isKindOfClass:[NSArray class]] && children.count) mediaObj = children.firstObject;
                        }
                        NSURL *url = [[[mediaObj valueForKey:@"media"] valueForKey:@"originalMediaRep"] valueForKey:@"fileURL"];
                        NSString *path = url.path;
                        if (!path.length) continue;

                        CMTimeRange range = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(root, editableSel, item);
                        CMTimeRange fullRange = ((CMTimeRange (*)(id, SEL, id))STRET_MSG)(
                            root, @selector(effectiveRangeOfObject:), item);
                        CMTime trim = [item respondsToSelector:@selector(trimmedOffset)]
                            ? ((CMTime (*)(id, SEL))STRET_MSG)(item, @selector(trimmedOffset)) : kCMTimeZero;

                        // Analyze the part of the clip the native range edit can remove,
                        // excluding the overlap accounted for by an adjacent transition.
                        double sourceStart = CMTimeGetSeconds(CMTimeAdd(trim, CMTimeSubtract(range.start, fullRange.start)));
                        double start = CMTimeGetSeconds(range.start);
                        double end = CMTimeGetSeconds(CMTimeRangeGetEnd(range));
                        if (!isfinite(sourceStart) || !isfinite(start) || !isfinite(end) || end <= start) continue;
                        [clips addObject:@{@"file": path, @"start": @(start), @"end": @(end), @"trim": @(sourceStart)}];
                    } @catch (NSException *e) {
                        SpliceKit_log(@"[Palette] Could not read clip for silence detection: %@", e.reason);
                    }
                }
            });

            if (!itemCount) {
                [self dismissProcessingHUD:hud];
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSAlert *a = [[NSAlert alloc] init];
                    a.messageText = @"No Clips in Timeline";
                    [a runModal];
                });
                return;
            }

            NSString *minDurStr = [NSString stringWithFormat:@"%.2f", minDuration];
            NSString *padStr = [NSString stringWithFormat:@"%.2f", padding];

            NSMutableArray<NSValue *> *silRanges = [NSMutableArray array];
            NSInteger analyzed = 0;

            for (NSDictionary *clip in clips) {
                NSString *file = clip[@"file"];
                double start = [clip[@"start"] doubleValue], end = [clip[@"end"] doubleValue];
                double trim = [clip[@"trim"] doubleValue];
                NSArray *options = @[@"--threshold", threshold, @"--min-duration", minDurStr, @"--padding", padStr,
                                     @"--start", [NSString stringWithFormat:@"%.4f", trim],
                                     @"--end", [NSString stringWithFormat:@"%.4f", trim + (end - start)]];
                NSDictionary *parameters = @{@"arguments": options};
                NSString *key = SpliceKitAnalysisCache_key(@"silence", file, parameters, detector);
                NSDictionary *result = SpliceKitAnalysisCache_get(key);
                if (!result) {
                    if (!key && ![[NSFileManager defaultManager] fileExistsAtPath:file]) continue;
                    NSTask *task = [[NSTask alloc] init];
                    task.executableURL = [NSURL fileURLWithPath:detector];
                    task.arguments = [@[file] arrayByAddingObjectsFromArray:options];
                    NSPipe *output = [NSPipe pipe];
                    task.standardOutput = output;
                    task.standardError = [NSFileHandle fileHandleWithNullDevice];
                    if (![task launchAndReturnError:nil]) continue;
                    NSData *data = [output.fileHandleForReading readDataToEndOfFile];
                    [task waitUntilExit];
                    if (task.terminationStatus != 0) continue;

                    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                    if (![json isKindOfClass:[NSDictionary class]] || json[@"error"] ||
                        ![json[@"silentRanges"] isKindOfClass:[NSArray class]]) continue;
                    result = json;
                    if (key && [key isEqualToString:SpliceKitAnalysisCache_key(@"silence", file, parameters, detector)]) {
                        SpliceKitAnalysisCache_put(key, result);
                    }
                }

                for (NSDictionary *range in result[@"silentRanges"]) {
                    double silenceStart = MAX(start + ([range[@"start"] doubleValue] - trim), start);
                    double silenceEnd = MIN(start + ([range[@"end"] doubleValue] - trim), end);
                    if (silenceEnd > silenceStart) {
                        [silRanges addObject:[NSValue valueWithCMTimeRange:CMTimeRangeFromTimeToTime(
                            CMTimeMakeWithSeconds(silenceStart, 1000000000), CMTimeMakeWithSeconds(silenceEnd, 1000000000))]];
                    }
                }
                analyzed++;
            }

            if (!silRanges.count) {
                [self dismissProcessingHUD:hud];
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSAlert *a = [[NSAlert alloc] init];
                    a.messageText = @"No Silences Found";
                    a.informativeText = [NSString stringWithFormat:
                        @"Analyzed %ld clip%@. No silent segments detected.\nThreshold: %@, Min: %@s",
                        (long)analyzed, analyzed==1?@"":@"s", threshold, minDurStr];
                    [a runModal];
                });
                return;
            }

            __block NSDictionary *edit = nil;
            dispatch_sync(dispatch_get_main_queue(), ^{
                id currentTimeline = SpliceKit_getActiveTimelineModule();
                id currentRoot = ((id (*)(id, SEL))objc_msgSend)(currentTimeline, @selector(rootItem));
                if (currentTimeline != timeline || currentRoot != root) {
                    edit = @{@"error": @"The active storyline changed during silence analysis."};
                    return;
                }
                edit = SpliceKitTranscript_deleteTimelineSilenceRanges(timeline, silRanges);
            });

            [self dismissProcessingHUD:hud];
            NSInteger done = [edit[@"deletedCount"] integerValue], total = silRanges.count;
            double totSil = [edit[@"timeRemoved"] doubleValue];
            NSString *failure = edit[@"error"];
            dispatch_async(dispatch_get_main_queue(), ^{
                NSAlert *a = [[NSAlert alloc] init];
                a.messageText = totSil > 0 ? @"Silences Removed" : @"Silences Not Removed";
                NSMutableString *message = [NSMutableString stringWithFormat:
                    @"Removed %ld of %ld silent segment%@ (%.1fs total).\nThreshold: %@, Min: %@s, Pad: %@s",
                    (long)done, (long)total, total==1?@"":@"s", totSil, threshold, minDurStr, padStr];
                if (failure) [message appendFormat:@"\n\n%@", failure];
                if (totSil > 0) [message appendString:@"\n\nUse Cmd+Z to undo."];
                a.informativeText = message;
                a.alertStyle = failure ? NSAlertStyleWarning : NSAlertStyleInformational;
                [a runModal];
            });
        }
    });
}

#pragma mark - Scene Detection Options
- (void)showSceneDetectionOptionsPanel {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSPanel *opts = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 380, 340)
            styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
            backing:NSBackingStoreBuffered defer:NO];
        opts.title = @"Detect Scene Changes";
        [opts center];

        NSView *v = opts.contentView;
        CGFloat y = 300;

        // --- Action ---
        NSTextField *actLabel = [NSTextField labelWithString:@"Action:"];
        actLabel.frame = NSMakeRect(20, y, 140, 20);
        [v addSubview:actLabel];

        NSPopUpButton *actPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(165, y - 2, 190, 26) pullsDown:NO];
        [actPop addItemsWithTitles:@[@"Detect only (report count)", @"Add markers at changes", @"Blade at changes"]];
        [actPop selectItemAtIndex:1];
        [v addSubview:actPop];

        // --- Threshold ---
        y -= 40;
        NSTextField *threshLabel = [NSTextField labelWithString:@"Sensitivity:"];
        threshLabel.frame = NSMakeRect(20, y, 140, 20);
        [v addSubview:threshLabel];

        NSPopUpButton *threshPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(165, y - 2, 190, 26) pullsDown:NO];
        [threshPop addItemsWithTitles:@[@"0.10 (very sensitive)", @"0.15 (sensitive)", @"0.20 (moderate)", @"0.25", @"0.35 (default)", @"0.50 (only major changes)"]];
        [threshPop selectItemAtIndex:2];
        [v addSubview:threshPop];

        // --- Sample interval ---
        y -= 40;
        NSTextField *intLabel = [NSTextField labelWithString:@"Sample interval:"];
        intLabel.frame = NSMakeRect(20, y, 140, 20);
        [v addSubview:intLabel];

        NSPopUpButton *intPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(165, y - 2, 190, 26) pullsDown:NO];
        [intPop addItemsWithTitles:@[@"Every frame (precise)", @"0.05s", @"0.1s", @"0.2s (fast)", @"0.5s (very fast)"]];
        [intPop selectItemAtIndex:0];
        [v addSubview:intPop];

        // --- Description ---
        y -= 50;
        NSTextField *desc = [NSTextField wrappingLabelWithString:
            @"Sensitivity: How different adjacent frames must be to count as a scene change. "
            @"Lower values detect more subtle changes (camera moves, lighting shifts). "
            @"Higher values only detect hard cuts.\n\n"
            @"Sample interval: How often to compare frames. "
            @"\"Every frame\" is most accurate but slower on long clips."];
        desc.frame = NSMakeRect(20, 60, 340, 120);
        desc.font = [NSFont systemFontOfSize:11];
        desc.textColor = [NSColor secondaryLabelColor];
        [v addSubview:desc];

        // --- Buttons ---
        NSButton *cancelBtn = [NSButton buttonWithTitle:@"Cancel" target:opts action:@selector(close)];
        cancelBtn.frame = NSMakeRect(180, 15, 80, 32);
        cancelBtn.bezelStyle = NSBezelStyleRounded;
        [v addSubview:cancelBtn];

        NSButton *runBtn = [NSButton buttonWithTitle:@"Detect" target:self action:@selector(_sceneOptionsRun:)];
        runBtn.frame = NSMakeRect(270, 15, 90, 32);
        runBtn.bezelStyle = NSBezelStyleRounded;
        runBtn.keyEquivalent = @"\r";
        [v addSubview:runBtn];

        objc_setAssociatedObject(runBtn, "panel", opts, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(runBtn, "actPop", actPop, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(runBtn, "threshPop", threshPop, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(runBtn, "intPop", intPop, OBJC_ASSOCIATION_RETAIN);

        [opts makeKeyAndOrderFront:nil];
    });
}

- (void)_sceneOptionsRun:(NSButton *)sender {
    NSPanel *panel = objc_getAssociatedObject(sender, "panel");
    NSPopUpButton *actPop = objc_getAssociatedObject(sender, "actPop");
    NSPopUpButton *threshPop = objc_getAssociatedObject(sender, "threshPop");
    NSPopUpButton *intPop = objc_getAssociatedObject(sender, "intPop");

    NSArray *actVals = @[@"detect", @"markers", @"blade"];
    NSString *action = actVals[actPop.indexOfSelectedItem];

    NSArray *threshVals = @[@0.10, @0.15, @0.20, @0.25, @0.35, @0.50];
    double threshold = [threshVals[threshPop.indexOfSelectedItem] doubleValue];

    NSArray *intVals = @[@0.0, @0.05, @0.1, @0.2, @0.5];
    double interval = [intVals[intPop.indexOfSelectedItem] doubleValue];
    // 0.0 means every frame — pass a very small value
    if (interval < 0.001) interval = 0.001;

    [panel close];

    // Show processing HUD
    NSPanel *hud = [self showProcessingHUD:@"Detecting scene changes..."];

    // Run on background
    extern NSDictionary *SpliceKit_handleDetectSceneChanges(NSDictionary *params);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *r = SpliceKit_handleDetectSceneChanges(@{
            @"action": action,
            @"threshold": @(threshold),
            @"sampleInterval": @(interval),
        });
        [self dismissProcessingHUD:hud];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSAlert *a = [[NSAlert alloc] init];
            if (r[@"error"]) {
                a.messageText = @"Scene Detection Error";
                a.informativeText = r[@"error"];
                a.alertStyle = NSAlertStyleWarning;
            } else {
                NSUInteger count = [r[@"count"] unsignedIntegerValue];
                double dur = [r[@"duration"] doubleValue];
                NSString *actionDesc = @"detected";
                if ([action isEqualToString:@"markers"]) actionDesc = @"marked";
                else if ([action isEqualToString:@"blade"]) actionDesc = @"bladed";
                a.messageText = count > 0
                    ? [NSString stringWithFormat:@"Scene Changes %@", [actionDesc capitalizedString]]
                    : @"No Scene Changes Found";
                a.informativeText = [NSString stringWithFormat:
                    @"%lu scene change%@ %@ in %.1fs of media.\n\nSensitivity: %.2f, Interval: %.2fs",
                    (unsigned long)count, count == 1 ? @"" : @"s", actionDesc, dur, threshold, interval];
                if (count == 0) {
                    a.informativeText = [a.informativeText stringByAppendingString:
                        @"\n\nTry lowering the sensitivity value to detect more subtle changes."];
                }
            }
            [a runModal];
        });
    });
}

#pragma mark - SpliceKit Options Panel
- (void)showBridgeOptionsPanel {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSPanel *opts = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 380, 380)
            styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
            backing:NSBackingStoreBuffered defer:NO];
        opts.title = @"SpliceKit Options";
        [opts center];

        NSView *v = opts.contentView;
        CGFloat y = 335;

        // --- Effect Drag as Adjustment Clip ---
        NSButton *effectDragCheck = [NSButton checkboxWithTitle:@"Effect Drag as Adjustment Clip"
                                                         target:self
                                                         action:@selector(_bridgeOptionEffectDragToggled:)];
        effectDragCheck.frame = NSMakeRect(20, y, 340, 20);
        effectDragCheck.state = SpliceKit_isEffectDragAsAdjustmentClipEnabled()
            ? NSControlStateValueOn : NSControlStateValueOff;
        objc_setAssociatedObject(effectDragCheck, "panel", opts, OBJC_ASSOCIATION_RETAIN);
        [v addSubview:effectDragCheck];

        y -= 22;
        NSTextField *effectDragDesc = [NSTextField wrappingLabelWithString:
            @"Allow dragging a video effect from the Effects Browser into empty space above a clip "
            @"to create an adjustment clip with that effect applied."];
        effectDragDesc.frame = NSMakeRect(38, y - 38, 320, 48);
        effectDragDesc.font = [NSFont systemFontOfSize:11];
        effectDragDesc.textColor = [NSColor secondaryLabelColor];
        [v addSubview:effectDragDesc];

        y -= 72;

        // --- Viewer Pinch-to-Zoom ---
        NSButton *pinchCheck = [NSButton checkboxWithTitle:@"Viewer Pinch-to-Zoom"
                                                    target:self
                                                    action:@selector(_bridgeOptionPinchZoomToggled:)];
        pinchCheck.frame = NSMakeRect(20, y, 340, 20);
        pinchCheck.state = SpliceKit_isViewerPinchZoomEnabled() ? NSControlStateValueOn : NSControlStateValueOff;
        objc_setAssociatedObject(pinchCheck, "panel", opts, OBJC_ASSOCIATION_RETAIN);
        [v addSubview:pinchCheck];

        y -= 22;
        NSTextField *pinchDesc = [NSTextField wrappingLabelWithString:
            @"Use trackpad pinch gestures to zoom the viewer. "
            @"Supports any zoom level, not just the preset percentages."];
        pinchDesc.frame = NSMakeRect(38, y - 30, 320, 40);
        pinchDesc.font = [NSFont systemFontOfSize:11];
        pinchDesc.textColor = [NSColor secondaryLabelColor];
        [v addSubview:pinchDesc];

        y -= 62;

        // --- Default Spatial Conform ---
        NSTextField *conformLabel = [NSTextField labelWithString:@"Default Spatial Conform:"];
        conformLabel.frame = NSMakeRect(20, y, 180, 20);
        [v addSubview:conformLabel];

        NSPopUpButton *conformPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(200, y - 2, 150, 26) pullsDown:NO];
        [conformPopup addItemsWithTitles:@[@"Fit (Default)", @"Fill", @"None"]];
        conformPopup.target = self;
        conformPopup.action = @selector(_bridgeOptionConformChanged:);
        objc_setAssociatedObject(conformPopup, "panel", opts, OBJC_ASSOCIATION_RETAIN);

        NSString *currentConform = SpliceKit_getDefaultSpatialConformType();
        if ([currentConform isEqualToString:@"fill"]) [conformPopup selectItemAtIndex:1];
        else if ([currentConform isEqualToString:@"none"]) [conformPopup selectItemAtIndex:2];
        else [conformPopup selectItemAtIndex:0];
        [v addSubview:conformPopup];

        y -= 24;
        NSTextField *conformDesc = [NSTextField wrappingLabelWithString:
            @"Override the default spatial conform type for newly added clips. "
            @"Fit letterboxes, Fill crops to fill the frame, None uses native resolution."];
        conformDesc.frame = NSMakeRect(38, y - 38, 320, 48);
        conformDesc.font = [NSFont systemFontOfSize:11];
        conformDesc.textColor = [NSColor secondaryLabelColor];
        [v addSubview:conformDesc];

        // --- Close button ---
        NSButton *closeBtn = [NSButton buttonWithTitle:@"Done" target:opts action:@selector(close)];
        closeBtn.frame = NSMakeRect(280, 15, 80, 32);
        closeBtn.bezelStyle = NSBezelStyleRounded;
        closeBtn.keyEquivalent = @"\r";
        [v addSubview:closeBtn];

        [opts makeKeyAndOrderFront:nil];
    });
}

- (void)_bridgeOptionPinchZoomToggled:(NSButton *)sender {
    BOOL enabled = (sender.state == NSControlStateValueOn);
    SpliceKit_setViewerPinchZoomEnabled(enabled);
}

- (void)_bridgeOptionEffectDragToggled:(NSButton *)sender {
    BOOL enabled = (sender.state == NSControlStateValueOn);
    SpliceKit_setEffectDragAsAdjustmentClipEnabled(enabled);
}

- (void)_bridgeOptionConformChanged:(NSPopUpButton *)sender {
    NSInteger idx = [sender indexOfSelectedItem];
    NSString *value;
    if (idx == 1) value = @"fill";
    else if (idx == 2) value = @"none";
    else value = @"fit";
    SpliceKit_setDefaultSpatialConformType(value);
}

@end

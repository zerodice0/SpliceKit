//
//  SpliceKitCommandPaletteOptions.m
//  Displays bridge and scene detection options and runs the chosen actions.
//

#import "SpliceKitCommandPaletteInternal.h"

@implementation SpliceKitCommandPalette (Options)

#pragma mark - Scene Detection Options
- (void)showSceneDetectionOptionsPanel {
    SpliceKit_executeOnMainThreadAsync(^{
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

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *response = SpliceKit_handleRequest(@{@"method": @"scene.detect", @"params": @{
            @"action": action,
            @"threshold": @(threshold),
            @"sampleInterval": @(interval),
        }});
        [self dismissProcessingHUD:hud];
        SpliceKit_executeOnMainThreadAsync(^{
            NSDictionary *r = response[@"result"];
            // A failed action is reported inside the detection result.
            id failure = response[@"error"] ?: r[@"error"];
            NSString *error = SpliceKit_jsonString([failure isKindOfClass:[NSDictionary class]] ? failure[@"message"] : failure);
            NSAlert *a = [[NSAlert alloc] init];
            if (!r || failure) {
                a.messageText = @"Scene Detection Error";
                a.informativeText = error ?: @"Scene detection did not return a result.";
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
    SpliceKit_executeOnMainThreadAsync(^{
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

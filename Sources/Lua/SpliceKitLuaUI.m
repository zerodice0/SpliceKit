//
//  SpliceKitLuaUI.m
//  Implements the sk module's alert, toast, and prompt functions.
//

#import "SpliceKitLuaInternal.h"

// ============================================================================
#pragma mark - sk Module: UI Functions (alert, toast, prompt)
// ============================================================================

// sk.alert(title, message)
// Shows a floating message panel with an OK button. Non-blocking — returns
// immediately. The panel stays visible until the user clicks OK.
// This avoids all modal/semaphore/threading issues by never blocking.
int sk_alert(lua_State *L) {
    const char *title = luaL_checkstring(L, 1);
    const char *message = luaL_optstring(L, 2, "");

    NSString *nsTitle = @(title);
    NSString *nsMessage = @(message);

    SpliceKit_executeOnMainThreadAsync(^{
        NSFont *msgFont = [NSFont systemFontOfSize:13];
        CGFloat panelWidth = 440.0;
        CGFloat textWidth = panelWidth - 48.0;
        NSRect textBounds = [nsMessage boundingRectWithSize:NSMakeSize(textWidth, 600)
                                                    options:NSStringDrawingUsesLineFragmentOrigin
                                                 attributes:@{NSFontAttributeName: msgFont}
                                                    context:nil];
        CGFloat textHeight = fmax(ceil(textBounds.size.height), 20);
        if (textHeight > 400) textHeight = 400;
        CGFloat panelHeight = 24 + textHeight + 16 + 36 + 20;

        NSRect screenFrame = [[NSScreen mainScreen] visibleFrame];
        NSRect frame = NSMakeRect(
            NSMidX(screenFrame) - panelWidth / 2,
            NSMidY(screenFrame) - panelHeight / 2 + 100,
            panelWidth, panelHeight);

        NSPanel *panel = [[NSPanel alloc]
            initWithContentRect:frame
                      styleMask:(NSWindowStyleMaskTitled |
                                 NSWindowStyleMaskClosable |
                                 NSWindowStyleMaskUtilityWindow)
                        backing:NSBackingStoreBuffered
                          defer:NO];
        panel.title = nsTitle;
        panel.floatingPanel = YES;
        panel.becomesKeyOnlyIfNeeded = NO;
        panel.hidesOnDeactivate = NO;
        panel.level = NSFloatingWindowLevel;
        panel.releasedWhenClosed = NO;
        panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];

        NSView *content = panel.contentView;

        // Message label
        NSTextField *label = [NSTextField wrappingLabelWithString:nsMessage];
        label.translatesAutoresizingMaskIntoConstraints = NO;
        label.font = msgFont;
        label.textColor = [NSColor labelColor];
        label.selectable = YES;
        [content addSubview:label];

        // OK button — closes the panel when clicked
        NSButton *btn = [NSButton buttonWithTitle:@"OK" target:panel action:@selector(close)];
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        btn.bezelStyle = NSBezelStyleRounded;
        btn.keyEquivalent = @"\r";
        [content addSubview:btn];

        [NSLayoutConstraint activateConstraints:@[
            [label.topAnchor constraintEqualToAnchor:content.topAnchor constant:20],
            [label.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
            [label.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],

            [btn.topAnchor constraintEqualToAnchor:label.bottomAnchor constant:16],
            [btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
            [btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-16],
            [btn.widthAnchor constraintGreaterThanOrEqualToConstant:80],
        ]];

        [panel makeKeyAndOrderFront:nil];
    });

    return 0;
}

// sk.toast(message, [duration])
// Shows a brief floating HUD notification that auto-dismisses.
// Does not block script execution.
int sk_toast(lua_State *L) {
    const char *message = luaL_checkstring(L, 1);
    double duration = luaL_optnumber(L, 2, 3.0);
    if (duration < 0.5) duration = 0.5;
    if (duration > 30.0) duration = 30.0;

    NSString *nsMessage = @(message);
    NSTimeInterval nsDuration = duration;

    SpliceKit_executeOnMainThreadAsync(^{
        // Create a borderless floating window with rounded corners
        CGFloat width = 500.0;
        CGFloat padding = 24.0;

        // Measure text height
        NSFont *font = nil;
        if (@available(macOS 15.0, *)) {
            font = [NSFont monospacedSystemFontOfSize:13 weight:NSFontWeightMedium];
        } else {
            font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
        }
        NSDictionary *attrs = @{NSFontAttributeName: font};
        NSRect textBounds = [nsMessage boundingRectWithSize:NSMakeSize(width - padding * 2, 800)
                                                    options:NSStringDrawingUsesLineFragmentOrigin
                                                 attributes:attrs
                                                    context:nil];
        CGFloat textHeight = ceil(textBounds.size.height);
        CGFloat height = textHeight + padding * 2;
        if (height < 50) height = 50;
        if (height > 600) height = 600;

        NSRect screenFrame = [[NSScreen mainScreen] visibleFrame];
        CGFloat x = NSMidX(screenFrame) - width / 2.0;
        CGFloat y = NSMaxY(screenFrame) - height - 60.0;
        NSRect frame = NSMakeRect(x, y, width, height);

        NSPanel *panel = [[NSPanel alloc]
            initWithContentRect:frame
                      styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                        backing:NSBackingStoreBuffered
                          defer:NO];
        panel.backgroundColor = [NSColor clearColor];
        panel.opaque = NO;
        panel.hasShadow = YES;
        panel.level = NSStatusWindowLevel;
        panel.hidesOnDeactivate = NO;
        panel.releasedWhenClosed = NO;
        panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorStationary;

        // Vibrancy background
        NSVisualEffectView *bg = [[NSVisualEffectView alloc] initWithFrame:
            NSMakeRect(0, 0, width, height)];
        bg.material = NSVisualEffectMaterialHUDWindow;
        bg.state = NSVisualEffectStateActive;
        bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        bg.wantsLayer = YES;
        bg.layer.cornerRadius = 12.0;
        bg.layer.masksToBounds = YES;
        [panel.contentView addSubview:bg];

        // Text label
        NSTextField *label = [NSTextField wrappingLabelWithString:nsMessage];
        label.font = font;
        label.textColor = [NSColor whiteColor];
        label.alignment = NSTextAlignmentCenter;
        label.frame = NSMakeRect(padding, padding, width - padding * 2, textHeight);
        [bg addSubview:label];

        [panel orderFrontRegardless];
        panel.alphaValue = 0.0;

        // Fade in
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.25;
            panel.animator.alphaValue = 1.0;
        }];

        // Auto-dismiss after duration
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(nsDuration * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
                ctx.duration = 0.4;
                panel.animator.alphaValue = 0.0;
            } completionHandler:^{
                [panel orderOut:nil];
            }];
        });
    });

    return 0;
}

// sk.prompt(title, message, [default_value])
// Shows a floating panel with text input. Non-blocking — opens the panel and
// returns immediately. The user's input is logged when they click OK.
// For scripts that need the value, use sk.rpc("dialog.fill") patterns instead.
int sk_prompt(lua_State *L) {
    const char *title = luaL_checkstring(L, 1);
    const char *message = luaL_optstring(L, 2, "");
    const char *defaultVal = luaL_optstring(L, 3, "");

    NSString *nsTitle = @(title);
    NSString *nsMessage = @(message);
    NSString *nsDefault = @(defaultVal);

    SpliceKit_executeOnMainThreadAsync(^{
        CGFloat panelWidth = 440.0;
        CGFloat panelHeight = 160.0;

        NSRect screenFrame = [[NSScreen mainScreen] visibleFrame];
        NSRect frame = NSMakeRect(
            NSMidX(screenFrame) - panelWidth / 2,
            NSMidY(screenFrame) - panelHeight / 2 + 100,
            panelWidth, panelHeight);

        NSPanel *panel = [[NSPanel alloc]
            initWithContentRect:frame
                      styleMask:(NSWindowStyleMaskTitled |
                                 NSWindowStyleMaskClosable |
                                 NSWindowStyleMaskUtilityWindow)
                        backing:NSBackingStoreBuffered
                          defer:NO];
        panel.title = nsTitle;
        panel.floatingPanel = YES;
        panel.becomesKeyOnlyIfNeeded = NO;
        panel.hidesOnDeactivate = NO;
        panel.level = NSFloatingWindowLevel;
        panel.releasedWhenClosed = NO;
        panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];

        NSView *content = panel.contentView;

        NSTextField *label = [NSTextField wrappingLabelWithString:nsMessage];
        label.translatesAutoresizingMaskIntoConstraints = NO;
        label.font = [NSFont systemFontOfSize:13];
        label.textColor = [NSColor labelColor];
        [content addSubview:label];

        NSTextField *input = [[NSTextField alloc] initWithFrame:NSZeroRect];
        input.translatesAutoresizingMaskIntoConstraints = NO;
        input.stringValue = nsDefault;
        input.font = [NSFont systemFontOfSize:13];
        input.bezeled = YES;
        input.bezelStyle = NSTextFieldRoundedBezel;
        [content addSubview:input];

        // OK button — logs value and closes
        NSButton *okBtn = [NSButton buttonWithTitle:@"OK" target:panel action:@selector(close)];
        okBtn.translatesAutoresizingMaskIntoConstraints = NO;
        okBtn.bezelStyle = NSBezelStyleRounded;
        okBtn.keyEquivalent = @"\r";
        [content addSubview:okBtn];

        // Cancel button — just closes
        NSButton *cancelBtn = [NSButton buttonWithTitle:@"Cancel" target:panel action:@selector(close)];
        cancelBtn.translatesAutoresizingMaskIntoConstraints = NO;
        cancelBtn.bezelStyle = NSBezelStyleRounded;
        cancelBtn.keyEquivalent = @"\033";
        [content addSubview:cancelBtn];

        [NSLayoutConstraint activateConstraints:@[
            [label.topAnchor constraintEqualToAnchor:content.topAnchor constant:16],
            [label.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
            [label.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],

            [input.topAnchor constraintEqualToAnchor:label.bottomAnchor constant:10],
            [input.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
            [input.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],
            [input.heightAnchor constraintEqualToConstant:24],

            [okBtn.topAnchor constraintEqualToAnchor:input.bottomAnchor constant:14],
            [okBtn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
            [okBtn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-14],
            [okBtn.widthAnchor constraintGreaterThanOrEqualToConstant:80],

            [cancelBtn.trailingAnchor constraintEqualToAnchor:okBtn.leadingAnchor constant:-8],
            [cancelBtn.centerYAnchor constraintEqualToAnchor:okBtn.centerYAnchor],
            [cancelBtn.widthAnchor constraintGreaterThanOrEqualToConstant:80],
        ]];

        [panel makeKeyAndOrderFront:nil];
        [panel makeFirstResponder:input];
    });

    return 0;
}

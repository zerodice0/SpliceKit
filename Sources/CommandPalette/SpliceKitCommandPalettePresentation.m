//
//  SpliceKitCommandPalettePresentation.m
//  Displays command suggestions and AI results, and animates palette transitions.
//

#import "SpliceKitCommandPaletteInternal.h"

static NSString *FCPCommandSignature(SpliceKitCommand *cmd) {
    if (!cmd) return @"";
    return [NSString stringWithFormat:@"%@|%@|%@", cmd.type ?: @"", cmd.action ?: @"", cmd.name ?: @""];
}

static NSString *FCPCommandListSignature(NSArray<SpliceKitCommand *> *commands) {
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:commands.count];
    for (SpliceKitCommand *cmd in commands) {
        [parts addObject:FCPCommandSignature(cmd)];
    }
    return [parts componentsJoinedByString:@";"];
}

@implementation SpliceKitCommandPalette (Presentation)

- (SpliceKitCommand *)commandNamed:(NSString *)name {
    if (name.length == 0) return nil;
    for (SpliceKitCommand *cmd in self.masterCommands) {
        if ([cmd.name isEqualToString:name]) return cmd;
    }
    return nil;
}

- (NSArray<SpliceKitCommand *> *)starterSuggestionCommands {
    NSMutableArray<SpliceKitCommand *> *starter = [NSMutableArray array];
    for (NSString *name in @[@"Blade", @"Open Transcript Editor", @"Remove Silences"]) {
        SpliceKitCommand *cmd = [self commandNamed:name];
        if (cmd) [starter addObject:cmd];
    }
    return starter;
}

- (NSArray<SpliceKitCommand *> *)topDisplayCommandsWithLimit:(NSUInteger)limit {
    NSMutableArray<SpliceKitCommand *> *results = [NSMutableArray array];
    for (SpliceKitCommand *cmd in self.filteredCommands) {
        if (cmd.isSeparatorRow) continue;
        [results addObject:cmd];
        if (results.count >= limit) break;
    }
    return results;
}

- (NSArray<SpliceKitCommand *> *)continuerCommandsForCommand:(SpliceKitCommand *)command limit:(NSUInteger)limit {
    NSMutableArray<SpliceKitCommand *> *results = [NSMutableArray array];
    if (!command) return results;
    for (SpliceKitCommand *candidate in self.masterCommands) {
        if (candidate == command || candidate.isSeparatorRow) continue;
        if (candidate.category == command.category) {
            [results addObject:candidate];
            if (results.count >= limit) break;
        }
    }
    return results;
}

- (void)clearBubbleStack:(NSStackView *)stack {
    NSArray<NSView *> *views = stack.arrangedSubviews.copy;
    for (NSView *view in views) {
        [stack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
}

// Palette feedback must keep running when a command enters a nested modal loop.
static void FCPPaletteAfter(NSTimeInterval delay, dispatch_block_t block) {
    NSTimer *timer = [NSTimer timerWithTimeInterval:delay repeats:NO block:^(NSTimer *unused) {
        block();
    }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
}

- (void)populateBubbleStack:(NSStackView *)stack
               withCommands:(NSArray<SpliceKitCommand *> *)commands
                   animated:(BOOL)animated
                   emphasis:(BOOL)emphasis {
    [self clearBubbleStack:stack];
    for (NSUInteger idx = 0; idx < commands.count; idx++) {
        SpliceKitSuggestionBubbleView *bubble = [[SpliceKitSuggestionBubbleView alloc] initWithFrame:NSZeroRect];
        [bubble configureWithCommand:commands[idx] emphasis:(emphasis && idx == 0)];
        [stack addArrangedSubview:bubble];
        [bubble.heightAnchor constraintEqualToConstant:48.0].active = YES;
        if (animated) {
            bubble.alphaValue = 0.0;
            bubble.hidden = NO;
            bubble.wantsLayer = YES;
            bubble.layer.transform = CATransform3DMakeTranslation(0.0, 10.0, 0.0);
            FCPPaletteAfter(0.03 * idx, ^{
                [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
                    context.duration = 0.22;
                    context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
                    bubble.animator.alphaValue = 1.0;
                } completionHandler:nil];
                [CATransaction begin];
                [CATransaction setAnimationDuration:0.26];
                bubble.layer.transform = CATransform3DIdentity;
                [CATransaction commit];
            });
        }
    }
}

- (void)animatePresentationView:(NSView *)view
                        visible:(BOOL)visible
                       animated:(BOOL)animated
                          delay:(NSTimeInterval)delay
                        yOffset:(CGFloat)yOffset
                          scale:(CGFloat)scale {
    if (!view) return;
    view.wantsLayer = YES;
    if (!animated) {
        view.hidden = !visible;
        view.alphaValue = visible ? 1.0 : 0.0;
        view.layer.transform = CATransform3DIdentity;
        return;
    }

    FCPPaletteAfter(delay, ^{
        if (visible) {
            view.hidden = NO;
            view.alphaValue = 0.0;
            view.layer.transform = CATransform3DConcat(CATransform3DMakeTranslation(0.0, yOffset, 0.0),
                                                       CATransform3DMakeScale(scale, scale, 1.0));
            [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
                context.duration = 0.22;
                context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
                view.animator.alphaValue = 1.0;
            } completionHandler:nil];
            [CATransaction begin];
            [CATransaction setAnimationDuration:0.28];
            [CATransaction setAnimationTimingFunction:[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut]];
            view.layer.transform = CATransform3DIdentity;
            [CATransaction commit];
        } else if (!view.hidden) {
            [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
                context.duration = 0.14;
                context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
                view.animator.alphaValue = 0.0;
            } completionHandler:^{
                view.hidden = YES;
            }];
            [CATransaction begin];
            [CATransaction setAnimationDuration:0.16];
            [CATransaction setAnimationTimingFunction:[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn]];
            view.layer.transform = CATransform3DConcat(CATransform3DMakeTranslation(0.0, yOffset, 0.0),
                                                       CATransform3DMakeScale(scale, scale, 1.0));
            [CATransaction commit];
        }
    });
}

- (NSString *)aiEngineDisplayName {
    switch (self.aiEngine) {
        case SpliceKitAIEngineGemma4: return @"Gemma 4";
        case SpliceKitAIEngineAppleAgentic: return @"Apple Intelligence+";
        case SpliceKitAIEngineAppleIntelligence:
        default: return @"Apple Intelligence";
    }
}

- (void)updateHeroStageAnimated:(BOOL)animated {
    if (!self.heroStageView || self.commandCommitAnimating) return;

    NSString *query = [self.searchField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    SpliceKitPalettePresentationState targetState = SpliceKitPalettePresentationStateHidden;
    NSArray<SpliceKitCommand *> *heroSuggestions = @[];
    NSArray<SpliceKitCommand *> *heroContinuer = @[];
    NSString *latencyText = @"";
    NSString *resultTitle = @"";
    NSString *resultSubtitle = @"";
    NSString *resultBadge = @"";
    NSString *resultFootnote = @"";
    NSString *resultSymbol = @"sparkles";
    NSColor *resultAccent = FCPPaletteColor(0.61, 0.61, 0.99, 0.95);

    if (self.aiLoading || self.dictationActive) {
        targetState = SpliceKitPalettePresentationStateLatencyPill;
    } else if (self.aiResults.count > 0) {
        targetState = SpliceKitPalettePresentationStateResultPlatter;
    }

    self.presentationState = targetState;

    CGFloat scrollAlpha = 1.0;
    CGFloat heroStageHeight = 0.0;
    switch (targetState) {
        case SpliceKitPalettePresentationStateHidden: {
            [self animatePresentationView:self.heroSuggestionStackView visible:NO animated:animated delay:0.0 yOffset:-8.0 scale:0.97];
            [self animatePresentationView:self.heroLatencyPillView visible:NO animated:animated delay:0.0 yOffset:-8.0 scale:0.96];
            [self animatePresentationView:self.heroResultPlatterView visible:NO animated:animated delay:0.0 yOffset:-10.0 scale:0.96];
            [self animatePresentationView:self.heroContinuerStackView visible:NO animated:animated delay:0.0 yOffset:6.0 scale:0.98];
            scrollAlpha = 1.0;
            break;
        }
        case SpliceKitPalettePresentationStateStarterSuggestions: {
            heroSuggestions = [self starterSuggestionCommands];
            [self animatePresentationView:self.heroSuggestionStackView visible:YES animated:animated delay:0.0 yOffset:8.0 scale:0.98];
            [self animatePresentationView:self.heroLatencyPillView visible:NO animated:animated delay:0.0 yOffset:-8.0 scale:0.96];
            [self animatePresentationView:self.heroResultPlatterView visible:NO animated:animated delay:0.0 yOffset:-10.0 scale:0.96];
            [self animatePresentationView:self.heroContinuerStackView visible:NO animated:animated delay:0.0 yOffset:6.0 scale:0.98];
            scrollAlpha = 1.0;
            break;
        }
        case SpliceKitPalettePresentationStateTypingSuggestions: {
            heroStageHeight = 138.0;
            NSArray<SpliceKitCommand *> *commands = [self topDisplayCommandsWithLimit:4];
            SpliceKitCommand *preview = commands.firstObject;
            heroContinuer = commands.count > 1
                ? [commands subarrayWithRange:NSMakeRange(1, MIN((NSUInteger)3, commands.count - 1))]
                : [self starterSuggestionCommands];
            resultTitle = preview.name ?: @"No exact command yet";
            resultSubtitle = preview.detail ?: @"Press Tab to ask Apple Intelligence+ or keep typing.";
            resultBadge = preview.categoryName ?: @"Suggestions";
            resultFootnote = preview ? @"Return executes · arrows browse" : @"Tab asks AI when the command list runs out";
            resultSymbol = preview ? FCPCommandSymbolName(preview) : @"sparkles";
            resultAccent = preview ? FCPCommandAccentColor(preview) : FCPPaletteColor(0.61, 0.61, 0.99, 0.95);
            [self animatePresentationView:self.heroSuggestionStackView visible:NO animated:animated delay:0.0 yOffset:-8.0 scale:0.97];
            [self animatePresentationView:self.heroLatencyPillView visible:NO animated:animated delay:0.0 yOffset:-8.0 scale:0.96];
            [self animatePresentationView:self.heroResultPlatterView visible:YES animated:animated delay:0.0 yOffset:10.0 scale:0.97];
            [self animatePresentationView:self.heroContinuerStackView visible:YES animated:animated delay:0.05 yOffset:8.0 scale:0.98];
            scrollAlpha = 0.92;
            break;
        }
        case SpliceKitPalettePresentationStateLatencyPill: {
            heroStageHeight = 72.0;
            latencyText = query.length > 0 ? query : (self.gemmaCurrentTask ?: @"Working...");
            [self animatePresentationView:self.heroSuggestionStackView visible:NO animated:animated delay:0.0 yOffset:-8.0 scale:0.97];
            [self animatePresentationView:self.heroResultPlatterView visible:NO animated:animated delay:0.0 yOffset:-8.0 scale:0.95];
            [self animatePresentationView:self.heroContinuerStackView visible:NO animated:animated delay:0.0 yOffset:8.0 scale:0.98];
            [self animatePresentationView:self.heroLatencyPillView visible:YES animated:animated delay:0.02 yOffset:12.0 scale:0.94];
            scrollAlpha = 0.74;
            break;
        }
        case SpliceKitPalettePresentationStateResultPlatter: {
            heroStageHeight = 138.0;
            NSString *title = @"AI Result";
            NSString *subtitle = @"Done.";
            NSString *badge = [self aiEngineDisplayName];
            if (self.aiResults.count == 1 && [self.aiResults[0][@"type"] isEqualToString:@"gemma_summary"]) {
                subtitle = self.aiResults[0][@"summary"] ?: @"Done.";
            } else if (self.aiResults.count > 0) {
                title = [NSString stringWithFormat:@"%lu action%@ ready",
                         (unsigned long)self.aiResults.count, self.aiResults.count == 1 ? @"" : @"s"];
                subtitle = @"Press Return to execute the generated action chain.";
            }
            heroContinuer = [self topDisplayCommandsWithLimit:3];
            resultTitle = title;
            resultSubtitle = subtitle;
            resultBadge = badge;
            resultFootnote = @"Return executes · Tab refines";
            [self animatePresentationView:self.heroSuggestionStackView visible:NO animated:animated delay:0.0 yOffset:-8.0 scale:0.97];
            [self animatePresentationView:self.heroLatencyPillView visible:NO animated:animated delay:0.0 yOffset:-10.0 scale:0.92];
            [self animatePresentationView:self.heroResultPlatterView visible:YES animated:animated delay:0.02 yOffset:10.0 scale:0.95];
            [self animatePresentationView:self.heroContinuerStackView visible:YES animated:animated delay:0.08 yOffset:8.0 scale:0.98];
            scrollAlpha = 0.76;
            break;
        }
        default:
            break;
    }

    NSString *signature = [NSString stringWithFormat:@"%ld|%@|%@|%@|%@|%@|%@|%@|%.3f",
                           (long)targetState,
                           query,
                           latencyText,
                           resultTitle,
                           resultSubtitle,
                           FCPCommandListSignature(heroSuggestions),
                           FCPCommandListSignature(heroContinuer),
                           resultBadge,
                           scrollAlpha];
    if ([self.heroStageSignature isEqualToString:signature]) {
        if (!animated) {
            self.scrollView.alphaValue = scrollAlpha;
        }
        return;
    }
    self.heroStageSignature = signature;

    if (heroSuggestions.count > 0) {
        [self populateBubbleStack:self.heroSuggestionStackView
                     withCommands:heroSuggestions
                         animated:animated
                         emphasis:NO];
    } else {
        [self clearBubbleStack:self.heroSuggestionStackView];
    }
    if (heroContinuer.count > 0) {
        [self populateBubbleStack:self.heroContinuerStackView withCommands:heroContinuer animated:animated emphasis:YES];
    } else {
        [self clearBubbleStack:self.heroContinuerStackView];
    }
    if (latencyText.length > 0) {
        [self.heroLatencyPillView configureWithText:latencyText];
    }
    if (resultTitle.length > 0 || resultSubtitle.length > 0) {
        [self.heroResultPlatterView configureWithTitle:resultTitle
                                              subtitle:resultSubtitle
                                                 badge:resultBadge
                                              footnote:resultFootnote
                                            symbolName:resultSymbol
                                                accent:resultAccent];
    }

    if (animated) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = 0.20;
            context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            self.heroStageHeightConstraint.animator.constant = heroStageHeight;
        } completionHandler:nil];
    } else {
        self.heroStageHeightConstraint.constant = heroStageHeight;
    }

    if (animated) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = 0.18;
            context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            self.scrollView.animator.alphaValue = scrollAlpha;
        } completionHandler:nil];
    } else {
        self.scrollView.alphaValue = scrollAlpha;
    }
}

- (void)performAnimatedExecutionForCommand:(SpliceKitCommand *)cmd {
    if (!cmd || self.commandCommitAnimating) return;

    self.commandCommitAnimating = YES;
    self.presentationGeneration += 1;
    NSUInteger generation = self.presentationGeneration;
    self.searchField.stringValue = cmd.name ?: @"";
    [self.heroLatencyPillView configureWithText:cmd.name ?: @"Working..."];
    [self animatePresentationView:self.heroSuggestionStackView visible:NO animated:YES delay:0.0 yOffset:-8.0 scale:0.97];
    [self animatePresentationView:self.heroContinuerStackView visible:NO animated:YES delay:0.0 yOffset:8.0 scale:0.98];
    [self animatePresentationView:self.heroResultPlatterView visible:NO animated:YES delay:0.0 yOffset:-8.0 scale:0.95];
    [self animatePresentationView:self.heroLatencyPillView visible:YES animated:YES delay:0.0 yOffset:12.0 scale:0.94];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.16;
        self.scrollView.animator.alphaValue = 0.70;
    } completionHandler:nil];

    [self relinquishPaletteFocus];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self executeCommand:cmd.action type:cmd.type];
    });

    FCPPaletteAfter(0.22, ^{
        if (generation != self.presentationGeneration) return;
        NSArray<SpliceKitCommand *> *continuer = [self continuerCommandsForCommand:cmd limit:3];
        [self.heroResultPlatterView configureWithTitle:(cmd.name ?: @"Ready")
                                              subtitle:(cmd.detail ?: @"Command prepared.")
                                                 badge:(cmd.categoryName ?: @"Command")
                                              footnote:@"Command sent"
                                            symbolName:FCPCommandSymbolName(cmd)
                                                accent:FCPCommandAccentColor(cmd)];
        [self populateBubbleStack:self.heroContinuerStackView withCommands:continuer animated:YES emphasis:YES];
        [self animatePresentationView:self.heroLatencyPillView visible:NO animated:YES delay:0.0 yOffset:-10.0 scale:0.92];
        [self animatePresentationView:self.heroResultPlatterView visible:YES animated:YES delay:0.0 yOffset:10.0 scale:0.95];
        [self animatePresentationView:self.heroContinuerStackView visible:YES animated:YES delay:0.06 yOffset:8.0 scale:0.98];
    });

    FCPPaletteAfter(0.64, ^{
        if (generation != self.presentationGeneration) return;
        [self hidePalette];
    });
}

- (void)animateResultsRefresh {
    if (!self.scrollView) return;
    self.scrollView.alphaValue = 0.88;
    self.scrollView.layer.transform = CATransform3DMakeTranslation(0.0, -4.0, 0.0);
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.18;
        context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        self.scrollView.animator.alphaValue = 1.0;
    } completionHandler:nil];
    [CATransaction begin];
    [CATransaction setAnimationDuration:0.18];
    self.scrollView.layer.transform = CATransform3DIdentity;
    [CATransaction commit];
}

- (void)animatePaletteShow {
    self.panel.ignoresMouseEvents = NO;
    self.panel.alphaValue = 0.0;
    self.backgroundView.layer.transform = CATransform3DMakeScale(0.985, 0.985, 1.0);
    [self.panel makeKeyAndOrderFront:nil];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.16;
        context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        self.panel.animator.alphaValue = 1.0;
    } completionHandler:nil];
    [CATransaction begin];
    [CATransaction setAnimationDuration:0.20];
    self.backgroundView.layer.transform = CATransform3DIdentity;
    [CATransaction commit];
}

- (void)animatePaletteHideWithCompletion:(dispatch_block_t)completion {
    const NSTimeInterval duration = 0.12;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = duration;
        self.panel.animator.alphaValue = 0.0;
    } completionHandler:nil];
    // Order out after the fade without depending on animation callback delivery in modal mode.
    FCPPaletteAfter(duration, completion);
}

@end

//
//  SpliceKitCommandPalette.m
//  Cmd+Shift+P opens a floating, vibrancy-backed command palette for Final Cut Pro.
//  Type a name to fuzzy-search registered commands, or press Tab to run a natural-
//  language request through the selected AI engine. The palette supports keyboard
//  navigation, right-click favorites, and browsing with an empty search field.
//

#import "SpliceKitCommandPaletteInternal.h"

void FCPPaletteRunAIWorker(dispatch_block_t work, void (^onError)(NSString *)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            work();
        } @catch (NSException *e) {
            NSString *error = e.reason ?: e.name;
            SpliceKit_log(@"[Palette AI] %@", error);
            SpliceKit_executeOnMainThreadAsync(^{ onError(error); });
        }
    });
}

NSString *FCPPaletteReadTaskOutput(NSTask *task, NSPipe *outPipe, NSPipe *errPipe,
                                   NSData **output, NSData **diagnostics) {
    NSFileHandle *stderrReader = errPipe.fileHandleForReading;
    dispatch_group_t readers = dispatch_group_create();
    __block NSData *stderrData = nil;
    __block NSString *stderrFailure = nil;
    // Either pipe can fill while the other is quiet, so drain them concurrently.
    dispatch_group_async(readers, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @try {
            NSError *error = nil;
            stderrData = [stderrReader readDataToEndOfFileAndReturnError:&error];
            stderrFailure = error.localizedDescription;
            if (error) [stderrReader closeAndReturnError:nil];
        } @catch (NSException *e) {
            stderrFailure = e.reason ?: e.name;
            [stderrReader closeAndReturnError:nil];
        }
    });

    NSFileHandle *stdoutReader = outPipe.fileHandleForReading;
    NSError *stdoutError = nil;
    *output = [stdoutReader readDataToEndOfFileAndReturnError:&stdoutError];
    if (stdoutError) [stdoutReader closeAndReturnError:nil];

    dispatch_group_wait(readers, DISPATCH_TIME_FOREVER);
    [task waitUntilExit];
    *diagnostics = stderrData;
    return stdoutError.localizedDescription ?: stderrFailure;
}

#pragma mark - SpliceKitCommandPalette
static NSString * const kCommandRowID = @"SpliceKitCommandRow";
static NSString * const kAIRowID = @"FCPAIRow";

static NSString * const kSeparatorRowID = @"FCPSeparatorRow";

@implementation SpliceKitCommandPalette

+ (instancetype)sharedPalette {
    static SpliceKitCommandPalette *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [self registerCommands];
        _filteredCommands = _allCommands;
        [self loadFavorites];

        // Gemma 4 defaults
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        if ([defaults objectForKey:@"SpliceKitAIEngine"]) {
            _aiEngine = [defaults integerForKey:@"SpliceKitAIEngine"];
        } else {
            _aiEngine = SpliceKitAIEngineAppleAgentic; // default to Apple Intelligence+
        }
        _gemmaModel = [defaults stringForKey:@"SpliceKitGemmaModel"] ?: @"unsloth/gemma-4-E4B-it-UD-MLX-4bit";
        _gemmaMaxIterations = 100;
    }
    return self;
}

#pragma mark - Show / Hide
- (void)showPalette {
    [self buildPanelIfNeeded];
    self.searchField.stringValue = @"";
    self.searchField.placeholderAttributedString = [[NSAttributedString alloc] initWithString:@"Ask SpliceKit or type a command"
                                                                                  attributes:@{
        NSForegroundColorAttributeName: FCPPaletteColor(0.92, 0.95, 1.0, 0.42),
        NSFontAttributeName: [NSFont systemFontOfSize:20 weight:NSFontWeightSemibold]
    }];
    self.inBrowseMode = NO;
    self.allCommands = self.masterCommands;
    self.filteredCommands = self.allCommands;
    self.aiLoading = NO;
    self.aiQuery = nil;
    self.aiResults = nil;
    self.aiError = nil;
    self.gemmaCancelled = NO;
    self.gemmaCurrentTask = nil;
    self.commandCommitAnimating = NO;
    self.heroStageSignature = nil;
    self.presentationGeneration += 1;
    [self.tableView reloadData];
    [self updateStatusLabel];

    // Restore saved position, or center on active screen
    NSString *savedFrame = [[NSUserDefaults standardUserDefaults] stringForKey:@"SpliceKitCommandPaletteFrame"];
    if (savedFrame) {
        [self.panel setFrameFromString:savedFrame];
    } else {
        NSScreen *screen = [NSScreen mainScreen];
        for (NSWindow *w in [NSApp windows]) {
            if (w.isMainWindow && w.screen) { screen = w.screen; break; }
        }
        CGFloat x = NSMidX(screen.visibleFrame) - self.panel.frame.size.width / 2;
        CGFloat y = NSMidY(screen.visibleFrame) + 60;
        [self.panel setFrameOrigin:NSMakePoint(x, y)];
    }

    [self updatePaletteChromeAnimated:NO];
    [self updateHeroStageAnimated:NO];
    [self animatePaletteShow];
    [self.panel makeFirstResponder:self.searchField];

    // Select first row
    if (self.filteredCommands.count > 0) {
        [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
                    byExtendingSelection:NO];
    }

    if (!self.localEventMonitor) {
        __weak typeof(self) weakSelf = self;
        self.localEventMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
            handler:^NSEvent *(NSEvent *event) {
                if (!weakSelf.panel.isKeyWindow) return event;

                // Escape -> cancel Gemma if running, go back to main if in browse mode, else close
                if (event.keyCode == 53) {
                    if (weakSelf.aiLoading && (weakSelf.aiEngine == SpliceKitAIEngineGemma4 ||
                                                weakSelf.aiEngine == SpliceKitAIEngineAppleAgentic)) {
                        weakSelf.gemmaCancelled = YES;
                        return nil;
                    }
                    if (weakSelf.dictationActive) {
                        [weakSelf stopDictation];
                    } else if (weakSelf.inBrowseMode) {
                        [weakSelf exitBrowseMode];
                    } else {
                        [weakSelf hidePalette];
                    }
                    return nil;
                }
                // Return -> execute
                if (event.keyCode == 36) {
                    [weakSelf executeSelectedCommand:nil];
                    return nil;
                }
                // Up/Down arrow -> navigate table (skip separator rows)
                if (event.keyCode == 126) { // Up
                    NSInteger row = weakSelf.tableView.selectedRow;
                    if (row > 0) {
                        NSInteger newRow = row - 1;
                        SpliceKitCommand *cmd = [weakSelf commandForDisplayRow:newRow];
                        if (cmd && cmd.isSeparatorRow && newRow > 0) newRow--;
                        FCPSelectSingleTableRow(weakSelf.tableView, newRow);
                    }
                    return nil;
                }
                if (event.keyCode == 125) { // Down
                    NSInteger row = weakSelf.tableView.selectedRow;
                    NSInteger max = weakSelf.tableView.numberOfRows - 1;
                    if (row < max) {
                        NSInteger newRow = row + 1;
                        SpliceKitCommand *cmd = [weakSelf commandForDisplayRow:newRow];
                        if (cmd && cmd.isSeparatorRow && newRow < max) newRow++;
                        FCPSelectSingleTableRow(weakSelf.tableView, newRow);
                    }
                    return nil;
                }
                // Tab -> trigger AI on current query
                if (event.keyCode == 48) {
                    NSString *query = weakSelf.searchField.stringValue;
                    if (query.length > 0) {
                        [weakSelf triggerAI:query];
                    }
                    return nil;
                }
                return event;
            }];
    }
}

- (void)relinquishPaletteFocus {
    self.panel.ignoresMouseEvents = YES;
    if (!self.panel.isKeyWindow) return;

    // Transfer key status before nil-target actions look up the responder chain.
    [NSApp.mainWindow makeKeyWindow];
    if (self.panel.isKeyWindow) [self.panel orderOut:nil];
}

- (void)hidePalette {
    [[NSUserDefaults standardUserDefaults] setObject:[self.panel stringWithSavedFrame]
                                              forKey:@"SpliceKitCommandPaletteFrame"];
    self.presentationGeneration += 1;
    NSUInteger generation = self.presentationGeneration;
    self.commandCommitAnimating = NO;
    [self relinquishPaletteFocus];
    [self stopDictation];
    [self animatePaletteHideWithCompletion:^{
        if (generation != self.presentationGeneration) return;
        [self.panel orderOut:nil];
        if (self.localEventMonitor) {
            [NSEvent removeMonitor:self.localEventMonitor];
            self.localEventMonitor = nil;
        }
    }];
}

- (void)togglePalette {
    if ([self isVisible]) {
        [self hidePalette];
    } else {
        [self showPalette];
    }
}

- (BOOL)isVisible {
    return self.panel.isVisible && !self.panel.ignoresMouseEvents;
}

#pragma mark - NSWindowDelegate
- (void)windowWillClose:(NSNotification *)notification {
    [[NSUserDefaults standardUserDefaults] setObject:[self.panel stringWithSavedFrame]
                                              forKey:@"SpliceKitCommandPaletteFrame"];
    [self stopDictation];
    if (self.localEventMonitor) {
        [NSEvent removeMonitor:self.localEventMonitor];
        self.localEventMonitor = nil;
    }
}

- (void)windowDidMove:(NSNotification *)notification {
    [[NSUserDefaults standardUserDefaults] setObject:[self.panel stringWithSavedFrame]
                                              forKey:@"SpliceKitCommandPaletteFrame"];
}

- (void)windowDidResize:(NSNotification *)notification {
    [[NSUserDefaults standardUserDefaults] setObject:[self.panel stringWithSavedFrame]
                                              forKey:@"SpliceKitCommandPaletteFrame"];
}

#pragma mark - NSControl Text Editing Delegate (arrow keys)
- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector {
    if (commandSelector == @selector(moveUp:)) {
        NSInteger row = self.tableView.selectedRow;
        if (row > 0) {
            NSInteger newRow = row - 1;
            SpliceKitCommand *cmd = [self commandForDisplayRow:newRow];
            if (cmd && cmd.isSeparatorRow && newRow > 0) newRow--;
            FCPSelectSingleTableRow(self.tableView, newRow);
        }
        return YES;
    }
    if (commandSelector == @selector(moveDown:)) {
        NSInteger row = self.tableView.selectedRow;
        NSInteger maxRow = self.tableView.numberOfRows - 1;
        if (row < maxRow) {
            NSInteger newRow = row + 1;
            SpliceKitCommand *cmd = [self commandForDisplayRow:newRow];
            if (cmd && cmd.isSeparatorRow && newRow < maxRow) newRow++;
            FCPSelectSingleTableRow(self.tableView, newRow);
        }
        return YES;
    }
    if (commandSelector == @selector(insertNewline:)) {
        [self executeSelectedCommand:nil];
        return YES;
    }
    if (commandSelector == @selector(cancelOperation:)) {
        if (self.dictationActive) {
            [self stopDictation];
        } else if (self.inBrowseMode) {
            [self exitBrowseMode];
        } else {
            [self hidePalette];
        }
        return YES;
    }
    return NO;
}

- (void)controlTextDidChange:(NSNotification *)notification {
    [self refreshSearchResultsForCurrentQuery];
}

#pragma mark - NSTableView DataSource / Delegate
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    NSInteger count = (NSInteger)self.filteredCommands.count;
    if (self.aiLoading || self.aiResults.count > 0) count += 1; // AI row
    return count;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    // AI loading/result row at the top
    if (self.aiLoading && row == 0) {
        FCPAIResultRowView *cell = [tableView makeViewWithIdentifier:kAIRowID owner:nil];
        if (!cell) {
            cell = [[FCPAIResultRowView alloc] initWithFrame:NSMakeRect(0, 0, 500, 40)];
            cell.identifier = kAIRowID;
        }
        if ((self.aiEngine == SpliceKitAIEngineGemma4 || self.aiEngine == SpliceKitAIEngineAppleAgentic)
            && self.gemmaCurrentTask.length > 0) {
            cell.label.stringValue = self.gemmaCurrentTask;
        } else if (self.aiEngine == SpliceKitAIEngineGemma4) {
            cell.label.stringValue = @"Asking Gemma 4...";
        } else if (self.aiEngine == SpliceKitAIEngineAppleAgentic) {
            cell.label.stringValue = @"Asking Apple Intelligence+...";
        } else {
            cell.label.stringValue = @"Asking Apple Intelligence...";
        }
        [cell.spinner startAnimation:nil];
        cell.spinner.hidden = NO;
        return cell;
    }

    if (self.aiResults.count > 0 && row == 0) {
        FCPAIResultRowView *cell = [tableView makeViewWithIdentifier:kAIRowID owner:nil];
        if (!cell) {
            cell = [[FCPAIResultRowView alloc] initWithFrame:NSMakeRect(0, 0, 500, 40)];
            cell.identifier = kAIRowID;
        }
        cell.spinner.hidden = YES;
        NSString *desc;
        // Gemma summary results use a single entry with type=gemma_summary
        if (self.aiResults.count == 1 && [self.aiResults[0][@"type"] isEqualToString:@"gemma_summary"]) {
            desc = self.aiResults[0][@"summary"] ?: @"Done.";
        } else {
            NSMutableString *mDesc = [NSMutableString stringWithString:@"AI: "];
            for (NSDictionary *a in self.aiResults) {
                NSString *label = a[@"action"] ?: a[@"name"] ?: nil;
                if (!label && a[@"seconds"]) {
                    label = [NSString stringWithFormat:@"%@s", a[@"seconds"]];
                }
                [mDesc appendFormat:@"%@ %@", a[@"type"], label ?: @"?"];
                if (a != self.aiResults.lastObject) [mDesc appendString:@" -> "];
            }
            desc = mDesc;
        }
        cell.label.stringValue = desc;
        cell.label.textColor = [NSColor controlAccentColor];
        return cell;
    }

    SpliceKitCommand *cmd = [self commandForDisplayRow:row];
    if (!cmd) return nil;

    // Separator row
    if (cmd.isSeparatorRow) {
        FCPSeparatorRowView *cell = [tableView makeViewWithIdentifier:kSeparatorRowID owner:nil];
        if (!cell) {
            cell = [[FCPSeparatorRowView alloc] initWithFrame:NSMakeRect(0, 0, 500, 20)];
            cell.identifier = kSeparatorRowID;
        }
        return cell;
    }

    SpliceKitCommandRowView *cell = [tableView makeViewWithIdentifier:kCommandRowID owner:nil];
    if (!cell) {
        cell = [[SpliceKitCommandRowView alloc] initWithFrame:NSMakeRect(0, 0, 500, 40)];
        cell.identifier = kCommandRowID;
    }

    [cell configureWithCommand:cmd
                   isFavorited:cmd.isFavoritedItem
                      selected:(tableView.selectedRow == row)];
    return cell;
}

- (NSTableRowView *)tableView:(NSTableView *)tableView rowViewForRow:(NSInteger)row {
    SpliceKitPaletteRowView *rowView = [[SpliceKitPaletteRowView alloc] initWithFrame:NSZeroRect];
    SpliceKitCommand *cmd = [self commandForDisplayRow:row];
    rowView.separatorRow = cmd.isSeparatorRow;
    return rowView;
}

- (CGFloat)tableView:(NSTableView *)tableView heightOfRow:(NSInteger)row {
    SpliceKitCommand *cmd = [self commandForDisplayRow:row];
    if (cmd && cmd.isSeparatorRow) return 20;

    // Gemma summary result row — compute height for wrapped text
    if (row == 0 && !self.aiLoading && self.aiResults.count == 1 &&
        [self.aiResults[0][@"type"] isEqualToString:@"gemma_summary"]) {
        NSString *text = self.aiResults[0][@"summary"] ?: @"Done.";
        CGFloat availableWidth = tableView.bounds.size.width - 50; // 12+16+8 leading + 12 trailing
        if (availableWidth < 100) availableWidth = 480;
        NSFont *font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        NSRect boundingRect = [text boundingRectWithSize:NSMakeSize(availableWidth, CGFLOAT_MAX)
                                                 options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                              attributes:@{NSFontAttributeName: font}
                                                 context:nil];
        CGFloat height = ceil(boundingRect.size.height) + 20; // 8 top + 8 bottom + 4 padding
        return MAX(height, 48);
    }

    return 62;
}

- (BOOL)tableView:(NSTableView *)tableView shouldSelectRow:(NSInteger)row {
    SpliceKitCommand *cmd = [self commandForDisplayRow:row];
    if (cmd && cmd.isSeparatorRow) return NO;
    return YES;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    // The hero stage is derived from query/AI state, not transient table selection.
    NSRange visibleRows = [self.tableView rowsInRect:self.tableView.visibleRect];
    if (visibleRows.length > 0 && self.tableView.numberOfColumns > 0) {
        NSIndexSet *rows = [NSIndexSet indexSetWithIndexesInRange:visibleRows];
        NSIndexSet *columns = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, self.tableView.numberOfColumns)];
        [self.tableView reloadDataForRowIndexes:rows columnIndexes:columns];
    }
}

- (SpliceKitCommand *)commandForDisplayRow:(NSInteger)row {
    NSInteger cmdIdx = row;
    if (self.aiLoading || self.aiResults.count > 0) cmdIdx -= 1;
    if (cmdIdx < 0 || cmdIdx >= (NSInteger)self.filteredCommands.count) return nil;
    return self.filteredCommands[cmdIdx];
}

- (NSMenu *)contextMenuForRow:(NSInteger)row {
    // Unused — context menu is now handled by menuNeedsUpdate: delegate
    return nil;
}

#pragma mark - NSMenuDelegate (right-click context menu)
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];

    NSInteger row = self.tableView.clickedRow;
    if (row < 0) return;

    SpliceKitCommand *cmd = [self commandForDisplayRow:row];
    if (!cmd || cmd.isSeparatorRow) return;
    if (!self.inBrowseMode) return;

    static NSSet *favoritableTypes = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        favoritableTypes = [NSSet setWithArray:@[
            @"effect_apply", @"transition_apply", @"generator_apply", @"title_apply"
        ]];
    });
    if (![favoritableTypes containsObject:cmd.type]) return;

    BOOL isFav = [self isFavorite:cmd];
    NSMenuItem *item = [[NSMenuItem alloc]
        initWithTitle:isFav ? @"Remove from Favorites" : @"Add to Favorites"
               action:@selector(toggleFavoriteFromMenu:)
        keyEquivalent:@""];
    item.target = self;
    item.representedObject = cmd;
    [menu addItem:item];
}

- (void)setAiEngine:(SpliceKitAIEngine)aiEngine {
    SpliceKit_executeOnMainThread(^{
        self->_aiEngine = aiEngine;
        if (aiEngine >= 0 && aiEngine < self.aiEnginePopup.numberOfItems &&
            self.aiEnginePopup.indexOfSelectedItem != aiEngine) {
            [self.aiEnginePopup selectItemAtIndex:aiEngine];
        }
    });
}

@end

//
//  SpliceKitCommandPaletteBrowse.m
//  Persists favorites and populates the command list for effect, transition, and favorites browsing.
//

#import "SpliceKitCommandPaletteInternal.h"

static NSString * const kSpliceKitFavoritesKey = @"SpliceKitCommandPaletteFavorites";

@implementation SpliceKitCommandPalette (Browse)

#pragma mark - Favorites
//
// Users can star commands (right-click -> Favorite). Favorites persist in
// NSUserDefaults and appear at the top of the command list when the search
// field is empty. O(1) lookups via a key set ("type::action").
//
static NSString *FCPFavoriteKey(NSString *type, NSString *action) {
    return [NSString stringWithFormat:@"%@::%@", type, action];
}

- (void)loadFavorites {
    NSArray *dicts = [[NSUserDefaults standardUserDefaults] arrayForKey:kSpliceKitFavoritesKey];
    _favoriteKeys = [NSMutableSet set];
    for (NSDictionary *d in dicts) {
        NSString *key = FCPFavoriteKey(d[@"type"], d[@"action"]);
        if (key) [_favoriteKeys addObject:key];
    }
}

- (void)saveFavorites {
    // favoriteKeys is the source of truth for membership; rebuild dicts from stored array + any additions
    // We keep the full dicts in NSUserDefaults for name/category metadata
    [[NSUserDefaults standardUserDefaults] synchronize];
}

- (NSArray<NSDictionary *> *)allFavoriteDicts {
    return [[NSUserDefaults standardUserDefaults] arrayForKey:kSpliceKitFavoritesKey] ?: @[];
}

- (BOOL)isFavorite:(SpliceKitCommand *)cmd {
    if (!cmd.type || !cmd.action) return NO;
    return [self.favoriteKeys containsObject:FCPFavoriteKey(cmd.type, cmd.action)];
}

- (void)addFavorite:(SpliceKitCommand *)cmd {
    NSString *key = FCPFavoriteKey(cmd.type, cmd.action);
    if ([self.favoriteKeys containsObject:key]) return; // already favorited
    [self.favoriteKeys addObject:key];

    NSMutableArray *dicts = [[self allFavoriteDicts] mutableCopy];
    [dicts addObject:@{
        @"type": cmd.type ?: @"",
        @"action": cmd.action ?: @"",
        @"name": cmd.name ?: @"",
        @"categoryName": cmd.categoryName ?: @"",
    }];
    [[NSUserDefaults standardUserDefaults] setObject:dicts forKey:kSpliceKitFavoritesKey];
}

- (void)removeFavorite:(SpliceKitCommand *)cmd {
    NSString *key = FCPFavoriteKey(cmd.type, cmd.action);
    [self.favoriteKeys removeObject:key];

    NSMutableArray *dicts = [[self allFavoriteDicts] mutableCopy];
    NSIndexSet *toRemove = [dicts indexesOfObjectsPassingTest:^BOOL(NSDictionary *d, NSUInteger idx, BOOL *stop) {
        return [FCPFavoriteKey(d[@"type"], d[@"action"]) isEqualToString:key];
    }];
    [dicts removeObjectsAtIndexes:toRemove];
    [[NSUserDefaults standardUserDefaults] setObject:dicts forKey:kSpliceKitFavoritesKey];
}

- (void)toggleFavoriteFromMenu:(NSMenuItem *)sender {
    SpliceKitCommand *cmd = sender.representedObject;
    if ([self isFavorite:cmd]) {
        [self removeFavorite:cmd];
    } else {
        [self addFavorite:cmd];
    }
    [self rebuildBrowseModeListWithFavorites];
}

- (void)injectFavoritesIntoCurrentList {
    if (!self.rawBrowseCommands || self.rawBrowseCommands.count == 0) return;

    NSMutableArray<SpliceKitCommand *> *favoriteCmds = [NSMutableArray array];
    NSMutableArray<SpliceKitCommand *> *regularCmds = [NSMutableArray array];

    for (SpliceKitCommand *cmd in self.rawBrowseCommands) {
        BOOL isFav = [self isFavorite:cmd];
        if (isFav) {
            // Create a copy for the favorites section
            SpliceKitCommand *favCopy = [[SpliceKitCommand alloc] init];
            favCopy.name = cmd.name;
            favCopy.action = cmd.action;
            favCopy.type = cmd.type;
            favCopy.category = cmd.category;
            favCopy.categoryName = cmd.categoryName;
            favCopy.shortcut = cmd.shortcut;
            favCopy.detail = cmd.detail;
            favCopy.keywords = cmd.keywords;
            favCopy.isFavoritedItem = YES;
            [favoriteCmds addObject:favCopy];
        }
        // Mark the original too so the star shows in the main list
        cmd.isFavoritedItem = isFav;
        [regularCmds addObject:cmd];
    }

    if (favoriteCmds.count > 0) {
        NSMutableArray *combined = [NSMutableArray array];
        [combined addObjectsFromArray:favoriteCmds];

        // Add separator
        SpliceKitCommand *separator = [[SpliceKitCommand alloc] init];
        separator.isSeparatorRow = YES;
        separator.name = @"";
        [combined addObject:separator];

        [combined addObjectsFromArray:regularCmds];
        self.allCommands = combined;
    } else {
        self.allCommands = regularCmds;
    }
    self.filteredCommands = self.allCommands;
}

- (void)rebuildBrowseModeListWithFavorites {
    [self injectFavoritesIntoCurrentList];
    NSString *query = self.searchField.stringValue;
    if (query.length > 0) {
        // When searching, use raw list (no favorites section) to avoid duplicates
        self.filteredCommands = [self searchCommandsInArray:self.rawBrowseCommands query:query];
    }
    [self.tableView reloadData];
    if (self.filteredCommands.count > 0) {
        [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
                    byExtendingSelection:NO];
    }
}

- (void)exitBrowseMode {
    self.inBrowseMode = NO;
    self.rawBrowseCommands = nil;
    self.allCommands = self.masterCommands;
    self.searchField.stringValue = @"";
    self.searchField.placeholderString = @"Type a command or describe what you want to do...";
    self.filteredCommands = self.allCommands;
    [self.tableView reloadData];
    [self updateStatusLabel];
    if (self.filteredCommands.count > 0) {
        [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
                    byExtendingSelection:NO];
    }
}

- (void)enterTransitionBrowseMode {
    if (![NSThread isMainThread]) {
        SpliceKit_executeOnMainThread(^{ [self enterTransitionBrowseMode]; });
        return;
    }
    // Show loading state immediately
    self.inBrowseMode = YES;
    self.allCommands = @[];
    self.filteredCommands = @[];
    self.searchField.stringValue = @"";
    self.searchField.placeholderString = @"Loading transitions...";
    [self.tableView reloadData];
    self.statusLabel.stringValue = @"Loading transitions...";

    // Fetch transitions on background thread
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            extern NSDictionary *SpliceKit_handleTransitionsList(NSDictionary *params);
            NSDictionary *r = SpliceKit_handleTransitionsList(@{});
            NSArray *transitions = r[@"transitions"];

            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    if (!transitions || transitions.count == 0) {
                        self.statusLabel.stringValue = r[@"error"] ?: @"No transitions found";
                        self.searchField.placeholderString = @"No transitions available. Esc to go back.";
                        return;
                    }

                    // Build command list from transitions
                    NSMutableArray<SpliceKitCommand *> *cmds = [NSMutableArray array];
                    for (NSDictionary *t in transitions) {
                        SpliceKitCommand *cmd = [[SpliceKitCommand alloc] init];
                        cmd.name = t[@"name"] ?: @"Unknown";
                        cmd.action = t[@"effectID"] ?: @"";
                        cmd.type = @"transition_apply";
                        cmd.category = SpliceKitCommandCategoryEffects;
                        cmd.categoryName = t[@"category"] ?: @"Transitions";
                        cmd.shortcut = @"";
                        cmd.detail = [NSString stringWithFormat:@"Apply %@ transition", t[@"name"]];
                        cmd.keywords = @[];
                        [cmds addObject:cmd];
                    }

                    self.rawBrowseCommands = cmds;
                    [self injectFavoritesIntoCurrentList];
                    self.searchField.placeholderString = @"Search transitions...";
                    [self.tableView reloadData];
                    self.statusLabel.stringValue = [NSString stringWithFormat:
                        @"%lu transitions | Type to filter | Right-click to favorite | Esc to go back", (unsigned long)cmds.count];

                    if (self.filteredCommands.count > 0) {
                        [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
                                    byExtendingSelection:NO];
                    }
                } @catch (NSException *e) {
                    SpliceKit_log(@"Exception populating transitions: %@", e.reason);
                    self.statusLabel.stringValue = [NSString stringWithFormat:@"Error: %@", e.reason];
                }
            });
        } @catch (NSException *e) {
            SpliceKit_log(@"Exception fetching transitions: %@", e.reason);
            dispatch_async(dispatch_get_main_queue(), ^{
                self.statusLabel.stringValue = [NSString stringWithFormat:@"Error: %@", e.reason];
                self.searchField.placeholderString = @"Error loading transitions. Esc to go back.";
            });
        }
    });
}

- (void)enterEffectBrowseMode:(NSString *)effectType {
    // Show loading state
    self.inBrowseMode = YES;
    self.allCommands = @[];
    self.filteredCommands = @[];
    self.searchField.stringValue = @"";

    NSDictionary *labels = @{
        @"filter": @"effects",
        @"generator": @"generators",
        @"title": @"titles",
        @"audio": @"audio effects",
    };
    NSString *label = labels[effectType] ?: @"effects";
    self.searchField.placeholderString = [NSString stringWithFormat:@"Loading %@...", label];
    [self.tableView reloadData];
    self.statusLabel.stringValue = [NSString stringWithFormat:@"Loading %@...", label];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            extern NSDictionary *SpliceKit_handleEffectsListAvailable(NSDictionary *params);
            NSDictionary *r = SpliceKit_handleEffectsListAvailable(@{@"type": effectType});
            NSArray *effects = r[@"effects"];

            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    if (!effects || effects.count == 0) {
                        self.statusLabel.stringValue = r[@"error"] ?: [NSString stringWithFormat:@"No %@ found", label];
                        self.searchField.placeholderString = [NSString stringWithFormat:@"No %@ available. Esc to go back.", label];
                        return;
                    }

                    NSMutableArray<SpliceKitCommand *> *cmds = [NSMutableArray array];
                    for (NSDictionary *e in effects) {
                        SpliceKitCommand *cmd = [[SpliceKitCommand alloc] init];
                        cmd.name = e[@"name"] ?: @"Unknown";
                        cmd.action = e[@"effectID"] ?: @"";
                        // Titles and generators are connected to the timeline via pasteboard,
                        // not applied as filters to selected clips
                        NSString *effType = e[@"type"] ?: @"filter";
                        if ([effType isEqualToString:@"title"]) {
                            cmd.type = @"title_apply";
                        } else if ([effType isEqualToString:@"generator"]) {
                            cmd.type = @"generator_apply";
                        } else {
                            cmd.type = @"effect_apply";
                        }
                        cmd.category = SpliceKitCommandCategoryEffects;
                        cmd.categoryName = e[@"category"] ?: label;
                        cmd.shortcut = @"";
                        cmd.detail = [NSString stringWithFormat:@"Apply %@", e[@"name"]];
                        cmd.keywords = @[];
                        [cmds addObject:cmd];
                    }

                    self.rawBrowseCommands = cmds;
                    [self injectFavoritesIntoCurrentList];
                    self.searchField.placeholderString = [NSString stringWithFormat:@"Search %@...", label];
                    [self.tableView reloadData];
                    self.statusLabel.stringValue = [NSString stringWithFormat:
                        @"%lu %@ | Type to filter | Right-click to favorite | Esc to go back", (unsigned long)cmds.count, label];

                    if (self.filteredCommands.count > 0) {
                        [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
                                    byExtendingSelection:NO];
                    }
                } @catch (NSException *e) {
                    SpliceKit_log(@"Exception populating effects: %@", e.reason);
                    self.statusLabel.stringValue = [NSString stringWithFormat:@"Error: %@", e.reason];
                }
            });
        } @catch (NSException *e) {
            SpliceKit_log(@"Exception fetching effects: %@", e.reason);
            dispatch_async(dispatch_get_main_queue(), ^{
                self.statusLabel.stringValue = [NSString stringWithFormat:@"Error: %@", e.reason];
            });
        }
    });
}

- (void)enterFavoritesBrowseMode {
    self.inBrowseMode = YES;
    self.searchField.stringValue = @"";
    self.searchField.placeholderString = @"Search favorites...";

    NSMutableArray<SpliceKitCommand *> *cmds = [NSMutableArray array];
    for (SpliceKitCommand *cmd in self.masterCommands ?: self.allCommands) {
        if (!cmd || cmd.isSeparatorRow) continue;
        if ([self isFavorite:cmd]) {
            [cmds addObject:cmd];
        }
    }

    self.rawBrowseCommands = cmds;
    [self injectFavoritesIntoCurrentList];
    [self.tableView reloadData];

    if (cmds.count == 0) {
        self.statusLabel.stringValue = @"No favorites yet";
        self.searchField.placeholderString = @"No favorites yet. Esc to go back.";
        return;
    }

    self.statusLabel.stringValue = [NSString stringWithFormat:
        @"%lu favorites | Type to filter | Right-click to unfavorite | Esc to go back",
        (unsigned long)cmds.count];
    [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
                    byExtendingSelection:NO];
}

- (NSString *)extractKeywordFromQuery:(NSString *)query {
    // Strip common filler words to get the meaningful keyword
    NSSet *stopWords = [NSSet setWithArray:@[
        @"add", @"apply", @"put", @"use", @"set", @"make", @"do", @"get", @"show",
        @"a", @"an", @"the", @"some", @"my", @"this", @"that", @"it",
        @"to", @"on", @"in", @"for", @"with", @"of",
        @"effect", @"effects", @"filter", @"transition", @"transitions",
        @"clip", @"video", @"audio", @"please", @"want", @"need", @"like",
        @"i", @"me", @"can", @"you",
    ]];
    NSArray *words = [[query lowercaseString] componentsSeparatedByCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableArray *keywords = [NSMutableArray array];
    for (NSString *word in words) {
        if (word.length > 1 && ![stopWords containsObject:word]) {
            [keywords addObject:word];
        }
    }
    return keywords.count > 0 ? [keywords componentsJoinedByString:@" "] : nil;
}

- (void)showMatchingEffects:(NSString *)keyword type:(NSString *)effectType {
    // Search installed effects/transitions matching the keyword and show as selectable rows
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            NSDictionary *r;
            NSString *applyType;
            if ([effectType isEqualToString:@"transition"]) {
                extern NSDictionary *SpliceKit_handleTransitionsList(NSDictionary *params);
                r = SpliceKit_handleTransitionsList(@{@"filter": keyword});
                applyType = @"transition_apply";
            } else {
                extern NSDictionary *SpliceKit_handleEffectsListAvailable(NSDictionary *params);
                r = SpliceKit_handleEffectsListAvailable(@{@"type": effectType, @"filter": keyword});
                applyType = @"effect_apply";
            }

            NSArray *items = r[@"effects"] ?: r[@"transitions"] ?: @[];

            SpliceKit_executeOnMainThreadAsync(^{
                if (items.count == 0) {
                    // No matches — show the AI result as-is
                    self.statusLabel.stringValue = [NSString stringWithFormat:
                        @"No %@s found matching '%@'", effectType, keyword];
                    return;
                }

                self.inBrowseMode = YES;
                NSMutableArray<SpliceKitCommand *> *cmds = [NSMutableArray array];
                for (NSDictionary *item in items) {
                    SpliceKitCommand *cmd = [[SpliceKitCommand alloc] init];
                    cmd.name = item[@"name"] ?: @"Unknown";
                    cmd.action = item[@"effectID"] ?: @"";
                    cmd.type = applyType;
                    cmd.category = SpliceKitCommandCategoryEffects;
                    cmd.categoryName = item[@"category"] ?: effectType;
                    cmd.shortcut = @"";
                    cmd.detail = [NSString stringWithFormat:@"Apply %@", item[@"name"]];
                    cmd.keywords = @[];
                    [cmds addObject:cmd];
                }

                self.rawBrowseCommands = cmds;
                [self injectFavoritesIntoCurrentList];
                self.aiResults = nil;
                self.aiError = nil;
                self.searchField.placeholderString = [NSString stringWithFormat:@"Showing %@s matching '%@'... Esc to go back", effectType, keyword];
                [self.tableView reloadData];
                self.statusLabel.stringValue = [NSString stringWithFormat:
                    @"%lu match%@ for '%@' | Return to apply | Esc to go back",
                    (unsigned long)cmds.count, cmds.count == 1 ? @"" : @"es", keyword];

                if (self.filteredCommands.count > 0) {
                    [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
                                byExtendingSelection:NO];
                }
            });
        } @catch (NSException *e) {
            SpliceKit_log(@"Exception in showMatchingEffects: %@", e.reason);
        }
    });
}

@end

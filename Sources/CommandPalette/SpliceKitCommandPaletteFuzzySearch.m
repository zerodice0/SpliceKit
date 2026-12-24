//
//  SpliceKitCommandPaletteFuzzySearch.m
//  Scores and ranks command matches for general search and browse mode.
//

#import "SpliceKitCommandPaletteInternal.h"

#pragma mark - Fuzzy Search
static NSData *FCPFuzzyText(NSString *text) {
    NSString *lower = text.lowercaseString;
    NSMutableData *data = [NSMutableData dataWithLength:lower.length * sizeof(unichar)];
    if (data.length != 0) {
        [lower getCharacters:data.mutableBytes range:NSMakeRange(0, lower.length)];
    }
    return data;
}

//
// Simple fuzzy matcher — walks through the query and target strings in lockstep,
// looking for a subsequence match (every character in the query appears in the
// target in order, but not necessarily adjacent). Scores higher for:
//   - Consecutive matching characters (the "bl" in "blade" beats "b...l...a")
//   - Matches at the start of a word (capital letters, after spaces)
//   - Shorter target strings (exact matches rank above partial ones)
//
// Returns 0 if not all query characters were found.
//
static CGFloat FCPFuzzyScore(NSData *query, NSData *target) {
    NSUInteger qLength = query.length / sizeof(unichar);
    if (qLength == 0) return 1.0;
    NSUInteger tLength = target.length / sizeof(unichar);
    if (qLength > tLength) return 0;
    const unichar *q = query.bytes;
    const unichar *t = target.bytes;

    NSUInteger qi = 0, ti = 0;
    CGFloat score = 0;
    CGFloat consecutiveBonus = 0;
    BOOL lastMatched = NO;

    while (qi < qLength && ti < tLength) {
        unichar qc = q[qi];
        unichar tc = t[ti];
        if (qc == tc) {
            score += 1.0;
            if (lastMatched) {
                consecutiveBonus += 0.5;
            }
            // Word-boundary matches are worth more — "cb" matching "Color Board" should score high
            if (ti == 0 || t[ti - 1] == ' ' ||
                (t[ti - 1] >= 'a' && tc >= 'A' && tc <= 'Z')) {
                score += 0.3;
            }
            lastMatched = YES;
            qi++;
        } else {
            lastMatched = NO;
        }
        ti++;
    }

    if (qi < qLength) return 0;

    score += consecutiveBonus;
    CGFloat normalized = score / (CGFloat)qLength;
    CGFloat lengthPenalty = 1.0 - ((CGFloat)(tLength - qLength) / (CGFloat)(tLength + 10));
    return normalized * lengthPenalty;
}

#pragma mark - SpliceKitCommand
@interface SpliceKitCommand ()
@property (atomic, strong) NSArray<NSData *> *cachedFuzzyTargets;
@end

@implementation SpliceKitCommand

- (void)setName:(NSString *)name {
    _name = name;
    self.cachedFuzzyTargets = nil;
}

- (void)setCategoryName:(NSString *)categoryName {
    _categoryName = categoryName;
    self.cachedFuzzyTargets = nil;
}

- (void)setDetail:(NSString *)detail {
    _detail = detail;
    self.cachedFuzzyTargets = nil;
}

- (void)setKeywords:(NSArray<NSString *> *)keywords {
    _keywords = keywords;
    self.cachedFuzzyTargets = nil;
}

- (CGFloat)fuzzyScoreForQuery:(NSData *)query cleaned:(NSData *)cleaned {
    NSArray<NSData *> *targets = self.cachedFuzzyTargets;
    if (!targets) {
        NSMutableArray<NSData *> *prepared = [NSMutableArray arrayWithCapacity:3 + self.keywords.count];
        [prepared addObject:FCPFuzzyText(self.name)];
        [prepared addObject:FCPFuzzyText(self.categoryName)];
        [prepared addObject:FCPFuzzyText(self.detail)];
        for (NSString *keyword in self.keywords) {
            [prepared addObject:FCPFuzzyText(keyword)];
        }
        self.cachedFuzzyTargets = targets = prepared;
    }

    NSData *name = targets[0];
    CGFloat nameScore = FCPFuzzyScore(query, name);
    if (cleaned) nameScore = MAX(nameScore, FCPFuzzyScore(cleaned, name));
    CGFloat keywordScore = 0;
    for (NSUInteger i = 3; i < targets.count; i++) {
        NSData *keyword = targets[i];
        CGFloat score = FCPFuzzyScore(query, keyword);
        if (cleaned) score = MAX(score, FCPFuzzyScore(cleaned, keyword));
        if (score > keywordScore) keywordScore = score;
    }
    CGFloat categoryScore = FCPFuzzyScore(query, targets[1]) * 0.5;
    CGFloat detailScore = FCPFuzzyScore(query, targets[2]) * 0.3;
    return MAX(MAX(nameScore, keywordScore), MAX(categoryScore, detailScore));
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %@/%@>", self.name, self.type, self.action];
}

@end

@implementation SpliceKitCommandPalette (FuzzySearch)

#pragma mark - Search / Filter
//
// Score name and keywords directly, category at 0.5 and detail at 0.3.
//

// Strip common stop words so natural-language queries like "add the default
// transition to all clips" match "Add Default Transition to All Clips" even
// though 'h' (from "the") doesn't appear in the target.
static NSString *FCPStripStopWords(NSString *query) {
    static NSSet *stopWords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        stopWords = [NSSet setWithObjects:
            @"the", @"a", @"an", @"my", @"this", @"that", @"please",
            @"can", @"you", @"i", @"me", @"it", @"its", @"with",
            @"for", @"on", @"of", @"is", @"and", @"or", nil];
    });
    NSMutableArray *words = [[query componentsSeparatedByString:@" "] mutableCopy];
    NSMutableArray *filtered = [NSMutableArray array];
    for (NSString *word in words) {
        if (word.length > 0 && ![stopWords containsObject:[word lowercaseString]]) {
            [filtered addObject:word];
        }
    }
    return filtered.count > 0 ? [filtered componentsJoinedByString:@" "] : query;
}

- (NSArray<SpliceKitCommand *> *)searchCommands:(NSString *)query {
    if (query.length == 0) return self.allCommands;

    // Try both raw query and stop-word-stripped version
    NSString *cleaned = FCPStripStopWords(query);
    NSData *queryText = FCPFuzzyText(query);
    NSData *cleanedText = [cleaned isEqualToString:query] ? nil : FCPFuzzyText(cleaned);

    NSMutableArray<SpliceKitCommand *> *results = [NSMutableArray array];
    for (SpliceKitCommand *cmd in self.allCommands) {
        CGFloat best = [cmd fuzzyScoreForQuery:queryText cleaned:cleanedText];
        if (best > 0.2) {
            cmd.score = best;
            [results addObject:cmd];
        }
    }

    [results sortUsingComparator:^NSComparisonResult(SpliceKitCommand *a, SpliceKitCommand *b) {
        if (a.score > b.score) return NSOrderedAscending;
        if (a.score < b.score) return NSOrderedDescending;
        return [a.name compare:b.name];
    }];

    return results;
}

- (void)refreshSearchResultsForCurrentQuery {
    NSString *query = self.searchField.stringValue;
    if (self.inBrowseMode && self.rawBrowseCommands) {
        if (query.length > 0) {
            // Search raw list (no favorites section) to avoid duplicates
            self.filteredCommands = [self searchCommandsInArray:self.rawBrowseCommands query:query];
        } else {
            // Restore favorites section when search is cleared
            [self injectFavoritesIntoCurrentList];
        }
    } else {
        self.filteredCommands = [self searchCommands:query];
    }
    // Only clear AI state if the query actually changed from what AI answered
    BOOL queryChanged = ![query isEqualToString:self.aiCompletedQuery ?: @""];
    if (queryChanged) {
        self.aiResults = nil;
        self.aiError = nil;
        self.aiCompletedQuery = nil;
        [self.aiDebounceTimer invalidate];
        self.aiDebounceTimer = nil;
    }

    [self.tableView reloadData];
    [self updateStatusLabel];
    [self updateHeroStageAnimated:YES];
    [self animateResultsRefresh];

    // Auto-select first row
    if (self.filteredCommands.count > 0) {
        [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0]
                    byExtendingSelection:NO];
    }

    // Debounced AI auto-trigger: only after 0.8s pause, no matches, and not already answered
    [self.aiDebounceTimer invalidate];
        if (query.length > 10 && [query containsString:@" "] &&
        self.filteredCommands.count == 0 && !self.aiLoading &&
        !self.dictationActive &&
        ![query isEqualToString:self.aiCompletedQuery]) {
        self.aiDebounceTimer = [NSTimer scheduledTimerWithTimeInterval:0.8
            target:self selector:@selector(aiDebounceTimerFired:)
            userInfo:query repeats:NO];
    }
}

- (void)aiDebounceTimerFired:(NSTimer *)timer {
    NSString *query = timer.userInfo;
    if ([query isEqualToString:self.searchField.stringValue] && !self.aiLoading) {
        [self triggerAI:query];
    }
}

- (NSArray<SpliceKitCommand *> *)searchCommandsInArray:(NSArray<SpliceKitCommand *> *)commands query:(NSString *)query {
    if (query.length == 0) return commands;

    NSData *queryText = FCPFuzzyText(query);
    NSMutableArray<SpliceKitCommand *> *results = [NSMutableArray array];
    for (SpliceKitCommand *cmd in commands) {
        if (cmd.isSeparatorRow) continue;
        CGFloat best = [cmd fuzzyScoreForQuery:queryText cleaned:nil];
        if (best > 0.2) {
            cmd.score = best;
            cmd.isFavoritedItem = [self isFavorite:cmd];
            [results addObject:cmd];
        }
    }
    [results sortUsingComparator:^NSComparisonResult(SpliceKitCommand *a, SpliceKitCommand *b) {
        if (a.score > b.score) return NSOrderedAscending;
        if (a.score < b.score) return NSOrderedDescending;
        return [a.name compare:b.name];
    }];
    return results;
}

@end

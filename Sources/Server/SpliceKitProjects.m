//
//  SpliceKitProjects.m
//  Libraries, events, projects, sharing, and clip selection by lane.
//

#import "SpliceKitServerInternal.h"
#import "SpliceKitBatchExportInternal.h"

#pragma mark - Share/Export Handler
NSDictionary *SpliceKit_handleShareExport(NSDictionary *params) {
    NSString *destination = SpliceKit_jsonString(params[@"destination"]);
    if (params[@"destination"] && !destination.length) return @{@"error": @"destination must be a non-empty string"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        NSString *busy = SpliceKit_exportBusyError();
        if (busy) { result = @{@"error": busy}; return; }

        result = destination
            ? SpliceKit_handleMenuExecute(@{@"menuPath": @[@"File", @"Share", destination]})
            : SpliceKit_sendAppAction(@"shareDefaultDestination:");
    });
    return result ?: @{@"error": @"Could not start Share export"};
}

#pragma mark - Library/Project Management
NSDictionary *SpliceKit_handleProjectCreate(NSDictionary *params) {
    // Trigger new project dialog - this opens the dialog
    return SpliceKit_sendAppAction(@"newProject:");
}

NSDictionary *SpliceKit_handleEventCreate(NSDictionary *params) {
    return SpliceKit_sendAppAction(@"newEvent:");
}

NSDictionary *SpliceKit_handleLibraryCreate(NSDictionary *params) {
    return SpliceKit_sendAppAction(@"newLibrary:");
}

#pragma mark - Open Project by Name
static NSString *SpliceKit_projectDisplayName(id object) {
    return [object respondsToSelector:@selector(displayName)]
        ? ((id (*)(id, SEL))objc_msgSend)(object, @selector(displayName)) ?: @"" : @"";
}

static NSString *SpliceKit_projectEventName(id sequence) {
    id event = [sequence respondsToSelector:@selector(event)]
        ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(event)) : nil;
    return SpliceKit_projectDisplayName(event);
}

static NSString *SpliceKit_projectRecordEventName(id record) {
    Class eventClass = objc_getClass("FFEventRecord");
    for (id item = record; eventClass && [item respondsToSelector:@selector(parentItem)]; ) {
        item = ((id (*)(id, SEL))objc_msgSend)(item, @selector(parentItem));
        if ([item isKindOfClass:eventClass]) return SpliceKit_projectDisplayName(item);
    }
    return @"";
}

static BOOL SpliceKit_projectIsInTrash(id object) {
    return [object respondsToSelector:@selector(isInTrash)] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(object, @selector(isInTrash));
}

NSDictionary *SpliceKit_handleProjectOpen(NSDictionary *params) {
    NSString *nameFilter = params[@"name"];
    NSString *eventFilter = params[@"event"];
    if (![nameFilter isKindOfClass:[NSString class]] || nameFilter.length == 0) {
        return @{@"error": @"name parameter required"};
    }
    if (eventFilter && ![eventFilter isKindOfClass:[NSString class]]) return @{@"error": @"event must be a string"};

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            // Step 1: Get active libraries
            Class libDocClass = objc_getClass("FFLibraryDocument");
            if (!libDocClass) {
                result = @{@"error": @"FFLibraryDocument class not found"};
                return;
            }

            SEL copyLibsSel = NSSelectorFromString(@"copyActiveLibraries");
            if (![libDocClass respondsToSelector:copyLibsSel]) {
                result = @{@"error": @"copyActiveLibraries not available"};
                return;
            }

            id libs = SpliceKit_activeLibraries();
            if (!libs || ![libs isKindOfClass:[NSArray class]] || [(NSArray *)libs count] == 0) {
                result = @{@"error": @"No active libraries found"};
                return;
            }

            id foundSequence = nil;
            NSString *foundName = nil;
            NSString *foundEvent = nil;
            NSString *foundLibrary = nil;
            NSInteger bestRank = 0;
            BOOL filterEvent = eventFilter.length > 0;

            // Flexo's allSequenceRecords walks library metadata without loading
            // project data. Resolve only an exact, non-trash match from that index.
            for (id lib in (NSArray *)libs) {
                if (![lib respondsToSelector:@selector(allSequenceRecords)]) continue;
                NSArray *records = ((id (*)(id, SEL))objc_msgSend)(lib, @selector(allSequenceRecords));
                for (id record in records) {
                    if (![SpliceKit_projectDisplayName(record) isEqualToString:nameFilter] ||
                        SpliceKit_projectIsInTrash(record) || ![record respondsToSelector:@selector(sequence)]) continue;
                    NSString *recordEvent = filterEvent ? SpliceKit_projectRecordEventName(record) : nil;
                    if (filterEvent && recordEvent.length > 0 &&
                        ![recordEvent localizedCaseInsensitiveContainsString:eventFilter]) continue;

                    id sequence = ((id (*)(id, SEL))objc_msgSend)(record, @selector(sequence));
                    NSString *seqName = SpliceKit_projectDisplayName(sequence);
                    if (![seqName isEqualToString:nameFilter] || SpliceKit_projectIsInTrash(sequence)) continue;
                    NSString *seqEvent = SpliceKit_projectEventName(sequence);
                    NSString *matchEvent = seqEvent.length > 0 ? seqEvent : recordEvent;
                    if (filterEvent && ![matchEvent localizedCaseInsensitiveContainsString:eventFilter]) continue;
                    foundSequence = sequence;
                    foundName = seqName;
                    foundEvent = seqEvent;
                    foundLibrary = SpliceKit_projectDisplayName(lib);
                    bestRank = 6;
                    break;
                }
                if (foundSequence) break;
            }

            if (!foundSequence) {
                // The legacy path also sees sequences inside event clips that are
                // absent from the project index. Keep it for misses and partial names.
                NSMutableDictionary<NSString *, NSMutableArray *> *available = [NSMutableDictionary dictionary];
                for (id lib in (NSArray *)libs) {
                    if (![lib respondsToSelector:@selector(_deepLoadedSequences)]) continue;
                    id sequences = ((id (*)(id, SEL))objc_msgSend)(lib, @selector(_deepLoadedSequences));
                    if (![sequences isKindOfClass:[NSArray class]] && ![sequences isKindOfClass:[NSSet class]]) continue;
                    NSString *libName = SpliceKit_projectDisplayName(lib);

                    for (id seq in sequences) {
                        NSString *seqName = SpliceKit_projectDisplayName(seq);
                        NSInteger rank = [seqName isEqualToString:nameFilter] ? 6
                            : [seqName localizedCaseInsensitiveCompare:nameFilter] == NSOrderedSame ? 5
                            : [seqName localizedCaseInsensitiveContainsString:nameFilter] ? 2 : 0;
                        if (rank > bestRank) {
                            id record = [seq respondsToSelector:@selector(targetSequenceRecord)]
                                ? ((id (*)(id, SEL))objc_msgSend)(seq, @selector(targetSequenceRecord)) : nil;
                            // Exact matches still outrank partial ones. Within an exact
                            // match, prefer a live project even if its letter case differs.
                            if (SpliceKit_projectIsInTrash(seq) || SpliceKit_projectIsInTrash(record)) {
                                rank = rank == 2 ? 1 : rank - 2;
                            }
                            if (rank > bestRank) {
                                NSString *seqEvent = SpliceKit_projectEventName(seq);
                                NSString *matchEvent = filterEvent && seqEvent.length == 0
                                    ? SpliceKit_projectRecordEventName(record) : seqEvent;
                                if (!filterEvent || [matchEvent localizedCaseInsensitiveContainsString:eventFilter]) {
                                    bestRank = rank;
                                    foundSequence = seq;
                                    foundName = seqName;
                                    foundEvent = seqEvent;
                                    foundLibrary = libName;
                                    if (rank == 6) break;
                                }
                            }
                        }
                    }
                    if (bestRank == 6) break;
                    if (!foundSequence) {
                        NSMutableArray *librarySequences = available[libName];
                        if (!librarySequences) available[libName] = librarySequences = [NSMutableArray array];
                        [librarySequences addObject:sequences];
                    }
                }

                if (!foundSequence) {
                    NSMutableArray *allSequences = [NSMutableArray array];
                    for (NSString *libName in available) {
                        for (id sequences in available[libName]) {
                            for (id seq in sequences) {
                                BOOL hasContent = [seq respondsToSelector:@selector(hasContainedItems)] &&
                                    ((BOOL (*)(id, SEL))objc_msgSend)(seq, @selector(hasContainedItems));
                                [allSequences addObject:@{
                                    @"name": SpliceKit_projectDisplayName(seq),
                                    @"event": SpliceKit_projectEventName(seq),
                                    @"library": libName,
                                    @"hasContent": @(hasContent),
                                }];
                            }
                        }
                    }
                    result = @{@"error": [NSString stringWithFormat:
                        @"No project matching name='%@'%@ found. Available: %@",
                        nameFilter,
                        eventFilter ? [NSString stringWithFormat:@" event='%@'", eventFilter] : @"",
                        allSequences]};
                    return;
                }
            }

            // Step 3: Load the sequence into the editor
            id app = ((id (*)(id, SEL))objc_msgSend)(
                objc_getClass("NSApplication"), @selector(sharedApplication));
            id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
            if (!delegate) {
                result = @{@"error": @"No app delegate"};
                return;
            }

            SEL aecSel = @selector(activeEditorContainer);
            if (![delegate respondsToSelector:aecSel]) {
                result = @{@"error": @"No activeEditorContainer"};
                return;
            }
            id editorContainer = ((id (*)(id, SEL))objc_msgSend)(delegate, aecSel);
            if (!editorContainer) {
                result = @{@"error": @"Editor container is nil"};
                return;
            }

            SEL loadSel = NSSelectorFromString(@"loadEditorForSequence:");
            if (![editorContainer respondsToSelector:loadSel]) {
                result = @{@"error": @"loadEditorForSequence: not available on editor container"};
                return;
            }

            ((void (*)(id, SEL, id))objc_msgSend)(editorContainer, loadSel, foundSequence);

            result = @{
                @"status": @"ok",
                @"project": foundName ?: @"",
                @"event": foundEvent ?: @"",
                @"library": foundLibrary ?: @"",
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}

#pragma mark - Select Clip at Playhead with Lane
NSDictionary *SpliceKit_handleSelectClipAtPlayheadLane(NSDictionary *params) {
    NSNumber *laneParam = params[@"lane"];
    if (!laneParam) return @{@"error": @"lane parameter required"};
    long long targetLane = [laneParam longLongValue];

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module"};
                return;
            }

            id sequence = nil;
            if ([timeline respondsToSelector:@selector(sequence)]) {
                sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            }
            if (!sequence) {
                result = @{@"error": @"No sequence in timeline"};
                return;
            }

            // Get playhead time
            SpliceKit_CMTime playhead = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(
                timeline, @selector(playheadTime));

            // Get all items including connected clips (anchoredItems)
            id primaryObj = nil;
            if ([sequence respondsToSelector:@selector(primaryObject)]) {
                primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
            }
            if (!primaryObj) {
                result = @{@"error": @"No primary object on sequence"};
                return;
            }

            // Collect spine items + their anchored items
            NSMutableArray *candidates = [NSMutableArray array];

            id spineItems = nil;
            if ([primaryObj respondsToSelector:@selector(containedItems)]) {
                spineItems = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));
            }

            SEL erSel = NSSelectorFromString(@"effectiveRangeOfObject:");
            BOOL canGetRange = [primaryObj respondsToSelector:erSel];

            if (spineItems && [spineItems isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)spineItems) {
                    // Check this spine item's anchored (connected) items
                    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
                    if ([item respondsToSelector:anchoredSel]) {
                        id anchored = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
                        if (anchored && [anchored isKindOfClass:[NSArray class]]) {
                            for (id connected in (NSArray *)anchored) {
                                long long lane = 0;
                                if ([connected respondsToSelector:@selector(anchoredLane)]) {
                                    lane = ((long long (*)(id, SEL))objc_msgSend)(
                                        connected, @selector(anchoredLane));
                                }
                                if (lane == targetLane) {
                                    [candidates addObject:connected];
                                }
                            }
                        }
                    }

                    // Also check spine items themselves (lane 0)
                    if (targetLane == 0) {
                        [candidates addObject:item];
                    }
                }
            }

            // Find candidate under playhead
            id bestMatch = nil;
            for (id item in candidates) {
                // Try to get time range of item
                if (canGetRange) {
                    @try {
                        SpliceKit_CMTimeRange range = ((SpliceKit_CMTimeRange (*)(id, SEL, id))STRET_MSG)(
                            primaryObj, erSel, item);
                        double startSec = (double)range.start.value / range.start.timescale;
                        double durSec = (double)range.duration.value / range.duration.timescale;
                        double endSec = startSec + durSec;
                        double playheadSec = (double)playhead.value / playhead.timescale;

                        if (playheadSec >= startSec - 0.001 && playheadSec <= endSec + 0.001) {
                            bestMatch = item;
                            break;
                        }
                    } @catch (NSException *e) {
                        continue;
                    }
                }

                // Fallback: check anchoredOffset for connected clips
                SEL offsetSel = NSSelectorFromString(@"anchoredOffset");
                if (!bestMatch && [item respondsToSelector:offsetSel]) {
                    SpliceKit_CMTime offset = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(item, offsetSel);
                    SpliceKit_CMTime dur = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(item, @selector(duration));
                    double startSec = (double)offset.value / offset.timescale;
                    double durSec = (double)dur.value / dur.timescale;
                    double endSec = startSec + durSec;
                    double playheadSec = (double)playhead.value / playhead.timescale;

                    if (playheadSec >= startSec - 0.001 && playheadSec <= endSec + 0.001) {
                        bestMatch = item;
                        break;
                    }
                }
            }

            if (!bestMatch) {
                result = @{@"error": [NSString stringWithFormat:
                    @"No clip found at playhead in lane %lld. Found %lu candidates in that lane.",
                    targetLane, (unsigned long)candidates.count]};
                return;
            }

            // Select using setSelectedItems: on the timeline module
            NSArray *selArray = @[bestMatch];
            SEL setSelSel = NSSelectorFromString(@"setSelectedItems:");
            if ([timeline respondsToSelector:setSelSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(timeline, setSelSel, selArray);
            } else {
                // Fallback: try selectItems:
                SEL selectSel = NSSelectorFromString(@"selectItems:");
                if ([timeline respondsToSelector:selectSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(timeline, selectSel, selArray);
                }
            }

            NSString *clipName = @"";
            if ([bestMatch respondsToSelector:@selector(displayName)]) {
                clipName = ((id (*)(id, SEL))objc_msgSend)(bestMatch, @selector(displayName)) ?: @"";
            }

            NSString *handle = SpliceKit_storeHandle(bestMatch);

            result = @{
                @"status": @"ok",
                @"lane": @(targetLane),
                @"clip": clipName,
                @"class": NSStringFromClass([bestMatch class]),
                @"handle": handle,
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}

//
//  SpliceKitStructureBlocks.m
//  Shows song structure as native captions or as a connected storyline of labeled gaps.
//

#import "SpliceKitStructureBlocksInternal.h"

#if defined(__x86_64__)
#define SB_STRET_MSG objc_msgSend_stret
#else
#define SB_STRET_MSG objc_msgSend
#endif

NSString * const kStructureStorylineName = @"SpliceKit Structure";

// --- Frame arithmetic helpers ---
static CMTime SB_frameDuration(id sequence) {
    SEL frameDurationSel = NSSelectorFromString(@"frameDuration");
    if ([sequence respondsToSelector:frameDurationSel]) {
        CMTime frame = ((CMTime (*)(id, SEL))SB_STRET_MSG)(sequence, frameDurationSel);
        if (frame.value > 0 && frame.timescale > 0) return frame;
    }
    return CMTimeMake(100, 2400);
}

static long long SB_frameCount(double seconds, CMTime frame, BOOL roundUp) {
    double fps = (double)frame.timescale / (double)frame.value;
    long long frames = roundUp ? (long long)ceil(seconds * fps) : (long long)floor(seconds * fps);
    return MAX(frames, 0);
}

static CMTime SB_makeTime(long long frames, CMTime frame) {
    return CMTimeMake(frames * frame.value, frame.timescale);
}

static id SB_newGap(CMTime duration, CMTime sampleDuration) {
    Class gapClass = objc_getClass("FFAnchoredGapGeneratorComponent");
    SEL gapSel = NSSelectorFromString(@"newGap:ofSampleDuration:");
    if (![gapClass respondsToSelector:gapSel]) return nil;
    typedef id (*NewGap)(id, SEL, CMTime, CMTime) __attribute__((ns_returns_retained));
    return ((NewGap)objc_msgSend)(gapClass, gapSel, duration, sampleDuration);
}

// --- Removal ---
static id SB_currentSequence(void) {
    id tm = SpliceKit_getActiveTimelineModule();
    if (!tm) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(tm, @selector(sequence));
}

static id SB_primaryObject(id sequence) {
    if (!sequence) return nil;
    SEL sel = NSSelectorFromString(@"primaryObject");
    if (![sequence respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(sequence, sel);
}

static NSUInteger SB_removeStoryline(id sequence, NSString *name) {
    id primary = SB_primaryObject(sequence);
    if (!primary) return 0;

    SEL itemsSel = NSSelectorFromString(@"containedItems");
    NSArray *items = [primary respondsToSelector:itemsSel]
        ? ((id (*)(id, SEL))objc_msgSend)(primary, itemsSel) : nil;
    if (![items isKindOfClass:[NSArray class]]) return 0;

    NSUInteger removed = 0;
    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    SEL displayNameSel = NSSelectorFromString(@"displayName");
    SEL removeSel1 = NSSelectorFromString(@"removeAnchoredItemsObject:");
    SEL removeSel2 = NSSelectorFromString(@"removeAnchoredObject:");

    for (id item in items) {
        if (![item respondsToSelector:anchoredSel]) continue;
        id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
        NSArray *anchored = nil;
        if ([anchoredRaw isKindOfClass:[NSSet class]])
            anchored = [(NSSet *)anchoredRaw allObjects];
        else if ([anchoredRaw isKindOfClass:[NSArray class]])
            anchored = anchoredRaw;
        if (!anchored.count) continue;

        for (id obj in anchored) {
            NSString *className = NSStringFromClass([obj class]) ?: @"";
            if (![className containsString:@"Collection"]) continue;

            NSString *dn = nil;
            @try {
                if ([obj respondsToSelector:displayNameSel]) {
                    id n = ((id (*)(id, SEL))objc_msgSend)(obj, displayNameSel);
                    if ([n isKindOfClass:[NSString class]]) dn = n;
                }
            } @catch (NSException *e) {}

            if (name.length > 0 && ![dn isEqualToString:name]) continue;

            if ([item respondsToSelector:removeSel1]) {
                ((void (*)(id, SEL, id))objc_msgSend)(item, removeSel1, obj);
                removed++;
            } else if ([item respondsToSelector:removeSel2]) {
                ((void (*)(id, SEL, id))objc_msgSend)(item, removeSel2, obj);
                removed++;
            }
        }
    }
    return removed;
}

static BOOL SB_hasStoryline(id sequence) {
    id primary = SB_primaryObject(sequence);
    if (!primary) return NO;
    SEL itemsSel = NSSelectorFromString(@"containedItems");
    NSArray *items = [primary respondsToSelector:itemsSel]
        ? ((id (*)(id, SEL))objc_msgSend)(primary, itemsSel) : nil;
    if (![items isKindOfClass:[NSArray class]]) return NO;

    SEL anchoredSel = NSSelectorFromString(@"anchoredItems");
    SEL displayNameSel = NSSelectorFromString(@"displayName");
    for (id item in items) {
        if (![item respondsToSelector:anchoredSel]) continue;
        id anchoredRaw = ((id (*)(id, SEL))objc_msgSend)(item, anchoredSel);
        NSArray *anchored = nil;
        if ([anchoredRaw isKindOfClass:[NSSet class]])
            anchored = [(NSSet *)anchoredRaw allObjects];
        else if ([anchoredRaw isKindOfClass:[NSArray class]])
            anchored = anchoredRaw;
        for (id obj in anchored) {
            NSString *className = NSStringFromClass([obj class]) ?: @"";
            if (![className containsString:@"Collection"]) continue;
            @try {
                if ([obj respondsToSelector:displayNameSel]) {
                    id n = ((id (*)(id, SEL))objc_msgSend)(obj, displayNameSel);
                    if ([n isKindOfClass:[NSString class]] && [n isEqualToString:kStructureStorylineName])
                        return YES;
                }
            } @catch (NSException *e) {}
        }
    }
    return NO;
}

// =================================================================
// Generate Structure Captions
// =================================================================
NSDictionary *SpliceKit_handleStructureGenerateCaptions(NSDictionary *params) {
    NSArray<NSDictionary *> *sections = params[@"sections"];
    if (!sections || ![sections isKindOfClass:[NSArray class]] || sections.count == 0)
        return @{@"error": @"sections array required (each: {label, start, end})"};

    NSUInteger firstSection = [sections indexOfObjectPassingTest:^BOOL(NSDictionary *section,
                                                                        __unused NSUInteger index,
                                                                        __unused BOOL *stop) {
        return [section[@"end"] doubleValue] - [section[@"start"] doubleValue] > 0;
    }];
    if (firstSection == NSNotFound) return @{@"error": @"No structure captions could be created"};

    __block NSUInteger captionCount = 0;
    NSString *error = SpliceKit_performTimelineEdit(@"Add Structure Captions",
        ^NSString *(__unused id timeline, id sequence, id root) {
            CMTime frame = SB_frameDuration(sequence);
            for (NSUInteger i = firstSection; i < sections.count; i++) {
                NSDictionary *section = sections[i];
                NSString *label = [section[@"label"] uppercaseString] ?: @"SECTION";
                double startSec = [section[@"start"] doubleValue];
                double durSec = [section[@"end"] doubleValue] - startSec;
                if (durSec <= 0) continue;

                long long startFrames = (long long)round(startSec * frame.timescale / frame.value);
                long long durFrames = (long long)round(durSec * frame.timescale / frame.value);
                NSString *failure = SpliceKit_addCaption(sequence, root, label,
                    SB_makeTime(startFrames, frame), SB_makeTime(MAX(durFrames, 1), frame), @"SRT", @"en");
                if (failure) return failure;
                captionCount++;
            }
            return nil;
        });
    if (error) return @{@"error": error};

    return @{
        @"status": @"ok",
        @"captionCount": @(captionCount),
        @"roles": @[@"SRT.en"],
    };
}

// =================================================================
// Generate Structure Blocks (connected storyline approach)
// =================================================================
// Takes sections [{label, start, end}] and connects a storyline of labeled gaps.
NSDictionary *SpliceKit_handleStructureGenerateBlocks(NSDictionary *params) {
    NSArray *sections = params[@"sections"];
    if (!sections || ![sections isKindOfClass:[NSArray class]] || sections.count == 0)
        return @{@"error": @"sections array required (each: {label, start, end})"};

    __block NSUInteger blockCount = 0;
    NSString *error = SpliceKit_performTimelineEdit(@"Add Structure Blocks",
        ^NSString *(__unused id timeline, id sequence, id root) {
            CMTime frame = SB_frameDuration(sequence);

            Class collClass = objc_getClass("FFAnchoredCollection");
            if (!collClass) return @"FFAnchoredCollection not found";

            typedef id (*InitCollection)(__attribute__((ns_consumed)) id, SEL, id)
                __attribute__((ns_returns_retained));
            id storyline = ((InitCollection)objc_msgSend)(
                [collClass alloc], NSSelectorFromString(@"initWithDisplayName:"), kStructureStorylineName);
            if (!storyline) return @"Failed to create storyline";

            SEL setIsSpineSel = NSSelectorFromString(@"setIsSpine:");
            if ([storyline respondsToSelector:setIsSpineSel])
                ((void (*)(id, SEL, BOOL))objc_msgSend)(storyline, setIsSpineSel, YES);

            SEL setContentCreatedSel = NSSelectorFromString(@"setContentCreated:");
            if ([storyline respondsToSelector:setContentCreatedSel])
                ((void (*)(id, SEL, id))objc_msgSend)(storyline, setContentCreatedSel, [NSDate date]);

            SEL setAngleIDSel = NSSelectorFromString(@"setAngleID:");
            if ([storyline respondsToSelector:setAngleIDSel])
                ((void (*)(id, SEL, id))objc_msgSend)(storyline, setAngleIDSel, @"");

            CMTime zero = SB_makeTime(0, frame);
            SEL setUnclippedStartSel = NSSelectorFromString(@"setUnclippedStart:");
            if ([storyline respondsToSelector:setUnclippedStartSel])
                ((void (*)(id, SEL, CMTime))objc_msgSend)(storyline, setUnclippedStartSel, zero);

            SEL addContainedSel = NSSelectorFromString(@"addObjectToContainedItems:");
            if (![storyline respondsToSelector:addContainedSel]) return @"Storyline cannot accept contained items";

            SEL setDisplayNameSel = NSSelectorFromString(@"setDisplayName:");
            long long cursorFrames = 0;
            for (NSDictionary *section in sections) {
                NSString *label = section[@"label"] ?: @"Section";
                double startSec = [section[@"start"] doubleValue];
                double durSec = [section[@"end"] doubleValue] - startSec;
                if (durSec <= 0) continue;

                long long startFrames = SB_frameCount(startSec, frame, YES);
                if (startFrames < cursorFrames) startFrames = cursorFrames;
                long long durationFrames = SB_frameCount(durSec, frame, NO);
                if (durationFrames <= 0) durationFrames = 1;

                if (startFrames > cursorFrames) {
                    id gap = SB_newGap(SB_makeTime(startFrames - cursorFrames, frame), frame);
                    if (gap) {
                        ((void (*)(id, SEL, id))objc_msgSend)(storyline, addContainedSel, gap);
                    }
                }

                id block = SB_newGap(SB_makeTime(durationFrames, frame), frame);
                if (!block) {
                    SpliceKit_log(@"[Structure] Failed to create gap block for '%@'", label);
                    continue;
                }

                if ([block respondsToSelector:setDisplayNameSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(block, setDisplayNameSel, [label uppercaseString]);
                }
                ((void (*)(id, SEL, id))objc_msgSend)(storyline, addContainedSel, block);
                cursorFrames = startFrames + durationFrames;
                blockCount++;
            }

            if (blockCount == 0) return @"No structure blocks could be created";

            SB_removeStoryline(sequence, kStructureStorylineName);
            return SpliceKit_connectTimelineItem(sequence, root, storyline, zero);
        });
    if (error) return @{@"error": error};

    return @{
        @"status": @"ok",
        @"blocks": @(blockCount),
        @"storylineName": kStructureStorylineName,
    };
}

// =================================================================
// Remove Structure Blocks
// =================================================================
NSDictionary *SpliceKit_handleStructureRemove(NSDictionary *params) {
    __block NSUInteger removed = 0;
    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        id sequence = SB_currentSequence();
        if (!sequence) { result = @{@"error": @"No active timeline"}; return; }
        removed = SB_removeStoryline(sequence, kStructureStorylineName);
    });

    if (result) return result;
    return @{
        @"status": @"ok",
        @"removed": @(removed),
    };
}

// =================================================================
// Toggle Structure Blocks
// =================================================================
NSDictionary *SpliceKit_handleStructureToggle(NSDictionary *params) {
    __block BOOL exists = NO;
    SpliceKit_executeOnMainThread(^{
        id sequence = SB_currentSequence();
        if (sequence) exists = SB_hasStoryline(sequence);
    });

    if (exists) {
        return SpliceKit_handleStructureRemove(params);
    } else {
        // Need sections to regenerate — check if they were passed
        if (params[@"sections"]) {
            return SpliceKit_handleStructureGenerateBlocks(params);
        }
        return @{@"error": @"No structure blocks to toggle. Pass sections array to create."};
    }
}

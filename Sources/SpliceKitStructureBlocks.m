//
//  SpliceKitStructureBlocks.m
//  SpliceKit
//
//  Shows song structure as native captions or a connected storyline of labeled gaps.
//
//  Also installs a right-click context menu on timeline items for changing block colors.
//

#import "SpliceKitTimelineEdit.h"
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

#if defined(__x86_64__)
#define SB_STRET_MSG objc_msgSend_stret
#else
#define SB_STRET_MSG objc_msgSend
#endif

static NSString * const kStructureStorylineName = @"SpliceKit Structure";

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

// =================================================================
// Context Menu — Right-click to change section color
// =================================================================

// Color presets for the context menu
static NSArray<NSDictionary *> *SB_colorPresets(void) {
    return @[
        @{@"name": @"Blue (Verse)",    @"r": @0.20, @"g": @0.50, @"b": @0.85},
        @{@"name": @"Orange (Chorus)", @"r": @0.95, @"g": @0.55, @"b": @0.10},
        @{@"name": @"Purple (Bridge)", @"r": @0.55, @"g": @0.25, @"b": @0.75},
        @{@"name": @"Gray (Intro)",    @"r": @0.40, @"g": @0.45, @"b": @0.55},
        @{@"name": @"Red (Drop)",      @"r": @0.90, @"g": @0.15, @"b": @0.15},
        @{@"name": @"Green",           @"r": @0.20, @"g": @0.70, @"b": @0.30},
        @{@"name": @"Teal",            @"r": @0.15, @"g": @0.65, @"b": @0.65},
        @{@"name": @"Pink",            @"r": @0.90, @"g": @0.35, @"b": @0.55},
        @{@"name": @"Yellow",          @"r": @0.95, @"g": @0.80, @"b": @0.10},
    ];
}

// Find a CHChannelText node in the generator's effect channel tree
static id SB_findTextChannel(id generator) {
    SEL effectSel = NSSelectorFromString(@"effect");
    if (![generator respondsToSelector:effectSel]) return nil;
    id effect = ((id (*)(id, SEL))objc_msgSend)(generator, effectSel);
    if (!effect) return nil;

    SEL chFolderSel = NSSelectorFromString(@"channelFolder");
    if (![effect respondsToSelector:chFolderSel]) return nil;
    id folder = ((id (*)(id, SEL))objc_msgSend)(effect, chFolderSel);
    if (!folder) return nil;

    Class textChannelClass = objc_getClass("CHChannelText");
    if (!textChannelClass) return nil;

    SEL subchannelsSel = NSSelectorFromString(@"subchannels");
    if (![folder respondsToSelector:subchannelsSel]) return nil;
    NSArray *subchannels = ((id (*)(id, SEL))objc_msgSend)(folder, subchannelsSel);

    for (id ch in subchannels) {
        if ([ch isKindOfClass:textChannelClass]) return ch;
    }
    return nil;
}

// Apply a new font color to a structure block generator
static void SB_applyColorToGenerator(id generator, CGFloat r, CGFloat g, CGFloat b) {
    id textChannel = SB_findTextChannel(generator);
    if (!textChannel) return;

    SEL getAttrSel = NSSelectorFromString(@"attributedString");
    if (![textChannel respondsToSelector:getAttrSel]) return;
    NSAttributedString *existing = ((id (*)(id, SEL))objc_msgSend)(textChannel, getAttrSel);
    if (!existing || existing.length == 0) return;

    NSString *text = existing.string;
    NSColor *newColor = [NSColor colorWithSRGBRed:r green:g blue:b alpha:1.0];

    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    // Preserve existing font
    NSDictionary *existingAttrs = [existing attributesAtIndex:0 effectiveRange:NULL];
    if (existingAttrs[NSFontAttributeName]) attrs[NSFontAttributeName] = existingAttrs[NSFontAttributeName];
    else attrs[NSFontAttributeName] = [NSFont boldSystemFontOfSize:36];
    attrs[NSForegroundColorAttributeName] = newColor;

    NSAttributedString *newAttr = [[NSAttributedString alloc] initWithString:text attributes:attrs];

    SEL setAttrSel = NSSelectorFromString(@"setAttributedString:");
    if ([textChannel respondsToSelector:setAttrSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(textChannel, setAttrSel, newAttr);
    }
}

// --- Context menu target (handles color change actions) ---

@interface SpliceKitStructureMenuHandler : NSObject
+ (instancetype)shared;
- (void)changeColor:(NSMenuItem *)sender;
@end

@implementation SpliceKitStructureMenuHandler {
    id _targetGenerator;
}

+ (instancetype)shared {
    static SpliceKitStructureMenuHandler *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (void)setTargetGenerator:(id)gen { _targetGenerator = gen; }

- (void)changeColor:(NSMenuItem *)sender {
    if (!_targetGenerator) return;
    NSDictionary *preset = sender.representedObject;
    if (!preset) return;

    CGFloat r = [preset[@"r"] doubleValue];
    CGFloat g = [preset[@"g"] doubleValue];
    CGFloat b = [preset[@"b"] doubleValue];
    SB_applyColorToGenerator(_targetGenerator, r, g, b);
    SpliceKit_log(@"[Structure] Changed block color to %@ (%.1f, %.1f, %.1f)",
                  preset[@"name"], r, g, b);
}

@end

// --- TLKTimelineView menuForEvent: swizzle ---

static IMP sOrigMenuForEvent = NULL;

// Check if a clicked item belongs to the structure storyline
static id SB_findStructureGeneratorAtClick(id timelineView, NSEvent *event) {
    // Get the timeline module and check selected items
    id tm = SpliceKit_getActiveTimelineModule();
    if (!tm) return nil;

    SEL selItemsSel = NSSelectorFromString(@"selectedItems");
    if (![tm respondsToSelector:selItemsSel]) return nil;
    NSArray *selectedItems = ((id (*)(id, SEL))objc_msgSend)(tm, selItemsSel);
    if (![selectedItems isKindOfClass:[NSArray class]] || selectedItems.count == 0) return nil;

    // Check if any selected item is a generator inside our structure storyline
    SEL displayNameSel = NSSelectorFromString(@"displayName");
    SEL parentSel = NSSelectorFromString(@"anchoredToObject");
    for (id item in selectedItems) {
        NSString *className = NSStringFromClass([item class]) ?: @"";
        if (![className containsString:@"Generator"]) continue;

        // Walk up to find the parent storyline
        if ([item respondsToSelector:parentSel]) {
            id parent = ((id (*)(id, SEL))objc_msgSend)(item, parentSel);
            // The parent might be a collection (our storyline) or a clip in the primary
            // Check if the parent collection is our structure storyline
            while (parent) {
                NSString *pClass = NSStringFromClass([parent class]) ?: @"";
                if ([pClass containsString:@"Collection"]) {
                    @try {
                        if ([parent respondsToSelector:displayNameSel]) {
                            id name = ((id (*)(id, SEL))objc_msgSend)(parent, displayNameSel);
                            if ([name isKindOfClass:[NSString class]] &&
                                [name isEqualToString:kStructureStorylineName]) {
                                return item;
                            }
                        }
                    } @catch (NSException *e) {}
                }
                // Walk up further
                if ([parent respondsToSelector:parentSel]) {
                    id nextParent = ((id (*)(id, SEL))objc_msgSend)(parent, parentSel);
                    if (nextParent == parent) break; // avoid infinite loop
                    parent = nextParent;
                } else {
                    break;
                }
            }
        }
    }
    return nil;
}

static NSMenu *SB_swizzled_menuForEvent(id self, SEL _cmd, NSEvent *event) {
    // Call the original menuForEvent: first
    NSMenu *menu = sOrigMenuForEvent
        ? ((NSMenu *(*)(id, SEL, NSEvent *))sOrigMenuForEvent)(self, _cmd, event)
        : nil;

    // Check if we right-clicked a structure block
    id structGen = SB_findStructureGeneratorAtClick(self, event);
    if (structGen) {
        [[SpliceKitStructureMenuHandler shared] setTargetGenerator:structGen];

        if (!menu) menu = [[NSMenu alloc] initWithTitle:@""];

        // Add separator if menu already has items
        if (menu.numberOfItems > 0) [menu addItem:[NSMenuItem separatorItem]];

        // Add "Section Color" submenu
        NSMenuItem *colorItem = [[NSMenuItem alloc] initWithTitle:@"Section Color"
                                                           action:nil
                                                    keyEquivalent:@""];
        NSMenu *colorMenu = [[NSMenu alloc] initWithTitle:@"Section Color"];

        for (NSDictionary *preset in SB_colorPresets()) {
            NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:preset[@"name"]
                                                          action:@selector(changeColor:)
                                                   keyEquivalent:@""];
            item.target = [SpliceKitStructureMenuHandler shared];
            item.representedObject = preset;

            // Create a color swatch image for the menu item
            NSImage *swatch = [[NSImage alloc] initWithSize:NSMakeSize(14, 14)];
            [swatch lockFocus];
            NSColor *c = [NSColor colorWithSRGBRed:[preset[@"r"] doubleValue]
                                             green:[preset[@"g"] doubleValue]
                                              blue:[preset[@"b"] doubleValue]
                                             alpha:1.0];
            [c setFill];
            [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(1, 1, 12, 12)
                                            xRadius:2 yRadius:2] fill];
            [swatch unlockFocus];
            item.image = swatch;

            [colorMenu addItem:item];
        }

        colorItem.submenu = colorMenu;
        [menu addItem:colorItem];
    }

    return menu;
}

// --- Install the context menu swizzle ---

void SpliceKit_installStructureBlockContextMenu(void) {
    Class cls = objc_getClass("TLKTimelineView");
    if (!cls) {
        SpliceKit_log(@"[Structure] TLKTimelineView not found, skipping context menu");
        return;
    }

    Method m = class_getInstanceMethod(cls, @selector(menuForEvent:));
    if (!m) {
        SpliceKit_log(@"[Structure] menuForEvent: not found on TLKTimelineView");
        return;
    }

    sOrigMenuForEvent = method_getImplementation(m);
    method_setImplementation(m, (IMP)SB_swizzled_menuForEvent);
    SpliceKit_log(@"[Structure] Installed TLKTimelineView menuForEvent: swizzle for section colors");
}

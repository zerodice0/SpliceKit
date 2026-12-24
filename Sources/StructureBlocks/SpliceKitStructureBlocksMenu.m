//
//  SpliceKitStructureBlocksMenu.m
//  Adds a timeline context menu for changing the color of structure blocks.
//

#import "SpliceKitStructureBlocksInternal.h"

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
static NSString *SB_applyColorToGenerator(id generator, NSDictionary *preset) {
    id textChannel = SB_findTextChannel(generator);
    SEL getAttrSel = NSSelectorFromString(@"attributedString");
    SEL setAttrSel = NSSelectorFromString(@"setAttributedString:");
    if (![textChannel respondsToSelector:getAttrSel] || ![textChannel respondsToSelector:setAttrSel])
        return @"The structure block does not have editable text";
    NSAttributedString *existing = ((id (*)(id, SEL))objc_msgSend)(textChannel, getAttrSel);
    if (existing.length == 0) return @"The structure block has no text";

    NSColor *color = [NSColor colorWithSRGBRed:[preset[@"r"] doubleValue]
                                        green:[preset[@"g"] doubleValue]
                                         blue:[preset[@"b"] doubleValue] alpha:1.0];
    NSMutableAttributedString *updated = [existing mutableCopy];
    [updated addAttribute:NSForegroundColorAttributeName value:color range:NSMakeRange(0, updated.length)];
    ((void (*)(id, SEL, id))objc_msgSend)(textChannel, setAttrSel, updated);
    return nil;
}

static BOOL SB_containsStructureGenerator(id sequence, id generator) {
    if (!generator) return NO;
    id primary = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
    NSArray *items = ((id (*)(id, SEL))objc_msgSend)(primary, @selector(containedItems));
    Class collectionClass = objc_getClass("FFAnchoredCollection");
    for (id item in items) {
        if (![item respondsToSelector:@selector(anchoredItems)]) continue;
        for (id anchored in ((id (*)(id, SEL))objc_msgSend)(item, @selector(anchoredItems))) {
            if (![anchored isKindOfClass:collectionClass]) continue;
            NSString *name = SpliceKit_jsonString(((id (*)(id, SEL))objc_msgSend)(anchored, @selector(displayName)));
            if (![name isEqualToString:kStructureStorylineName]) continue;
            NSArray *contents = ((id (*)(id, SEL))objc_msgSend)(anchored, @selector(containedItems));
            if (contents && [contents indexOfObjectIdenticalTo:generator] != NSNotFound) return YES;
        }
    }
    return NO;
}

// --- Context menu target (handles color change actions) ---
@interface SpliceKitStructureMenuHandler : NSObject
+ (instancetype)shared;
- (void)changeColor:(NSMenuItem *)sender;
@end

@implementation SpliceKitStructureMenuHandler

+ (instancetype)shared {
    static SpliceKitStructureMenuHandler *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (void)changeColor:(NSMenuItem *)sender {
    @try {
        NSDictionary *choice = sender.representedObject;
        id generator = choice[@"generator"];
        NSDictionary *preset = choice[@"preset"];
        NSString *error = SpliceKit_performTimelineEdit(@"Change Structure Block Color",
            ^NSString *(__unused id timeline, id sequence, __unused id root) {
                if (!SB_containsStructureGenerator(sequence, generator)) return @"The structure block is no longer in the timeline";
                return SB_applyColorToGenerator(generator, preset);
            });
        if (error) SpliceKit_log(@"[Structure] %@", error);
    } @catch (NSException *e) {
        SpliceKit_log(@"[Structure] Could not change the block color: %@", e.reason);
    }
}

@end

// --- TLKTimelineView menuForEvent: swizzle ---
static IMP sOrigMenuForEvent = NULL;

static id SB_selectedStructureGenerator(void) {
    id timeline = SpliceKit_getActiveTimelineModule();
    SEL selectedSel = NSSelectorFromString(@"selectedItems");
    if (![timeline respondsToSelector:selectedSel]) return nil;
    NSArray *selected = ((id (*)(id, SEL))objc_msgSend)(timeline, selectedSel);
    if (![selected isKindOfClass:[NSArray class]] || selected.count == 0) return nil;
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    for (id item in selected) {
        if ([NSStringFromClass([item class]) containsString:@"Generator"] &&
            SB_containsStructureGenerator(sequence, item)) return item;
    }
    return nil;
}

static NSMenu *SB_swizzled_menuForEvent(id self, SEL _cmd, NSEvent *event) {
    // Call the original menuForEvent: first
    NSMenu *menu = sOrigMenuForEvent
        ? ((NSMenu *(*)(id, SEL, NSEvent *))sOrigMenuForEvent)(self, _cmd, event)
        : nil;

    @try {
        id structGen = SB_selectedStructureGenerator();
        if (!structGen) return menu;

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
            item.representedObject = @{@"preset": preset, @"generator": structGen};

            NSColor *color = [NSColor colorWithSRGBRed:[preset[@"r"] doubleValue]
                                                green:[preset[@"g"] doubleValue]
                                                 blue:[preset[@"b"] doubleValue] alpha:1.0];
            item.image = [NSImage imageWithSize:NSMakeSize(14, 14) flipped:NO
                                drawingHandler:^BOOL(NSRect rect) {
                [color setFill];
                [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(rect, 1, 1)
                                                 xRadius:2 yRadius:2] fill];
                return YES;
            }];

            [colorMenu addItem:item];
        }

        colorItem.submenu = colorMenu;
        if (!menu) menu = [[NSMenu alloc] initWithTitle:@""];
        if (menu.numberOfItems > 0) [menu addItem:[NSMenuItem separatorItem]];
        [menu addItem:colorItem];
    } @catch (NSException *e) {
        SpliceKit_log(@"[Structure] Could not extend the context menu: %@", e.reason);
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

    IMP original = method_getImplementation(m);
    if (original == (IMP)SB_swizzled_menuForEvent) return;
    sOrigMenuForEvent = original;
    method_setImplementation(m, (IMP)SB_swizzled_menuForEvent);
    SpliceKit_log(@"[Structure] Installed TLKTimelineView menuForEvent: swizzle for section colors");
}

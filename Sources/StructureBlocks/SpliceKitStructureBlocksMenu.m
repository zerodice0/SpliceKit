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

@implementation SpliceKitStructureMenuHandler

{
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

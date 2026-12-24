//
//  SpliceKitInspectorTitle.m
//  Reads title text and font information from inspector channels.
//

#import "SpliceKitInspectorInternal.h"

#pragma mark - Title Text Inspection

// Walk CHChannelFolder tree to find CHChannelText instances and read their content.
// Returns text string, font info (from NSAttributedString), and channel metadata.
void SpliceKit_collectTitleText(id folder, NSMutableArray *results, int depth) {
    if (!folder || depth > 12) return;

    // Check if this is a CHChannelText (has -string and -attributedString)
    Class chTextClass = objc_getClass("CHChannelText");
    if (chTextClass && [folder isKindOfClass:chTextClass]) {
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];

        @try {
            SEL strSel = NSSelectorFromString(@"string");
            if ([folder respondsToSelector:strSel]) {
                id str = ((id (*)(id, SEL))objc_msgSend)(folder, strSel);
                if (str) entry[@"text"] = [str description];
            }
        } @catch (NSException *e) {}

        // Extract font info from NSAttributedString
        @try {
            SEL asSel = NSSelectorFromString(@"attributedString");
            if ([folder respondsToSelector:asSel]) {
                NSAttributedString *attrStr = ((id (*)(id, SEL))objc_msgSend)(folder, asSel);
                if (attrStr && attrStr.length > 0) {
                    NSDictionary *attrs = [attrStr attributesAtIndex:0 effectiveRange:NULL];
                    NSFont *font = attrs[NSFontAttributeName];
                    if (font) {
                        entry[@"fontName"] = font.fontName;
                        entry[@"fontFamily"] = font.familyName;
                        entry[@"fontSize"] = @(font.pointSize);
                    }
                    NSColor *color = attrs[NSForegroundColorAttributeName];
                    if (color) {
                        NSColor *rgb = [color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
                        if (rgb) {
                            entry[@"textColor"] = [NSString stringWithFormat:@"%.3f %.3f %.3f %.3f",
                                rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent];
                        }
                    }
                }
            }
        } @catch (NSException *e) {}

        // Channel metadata
        @try {
            SEL nameSel = NSSelectorFromString(@"name");
            if ([folder respondsToSelector:nameSel]) {
                id name = ((id (*)(id, SEL))objc_msgSend)(folder, nameSel);
                if (name) entry[@"channelName"] = [name description];
            }
            SEL idSel = NSSelectorFromString(@"channelID");
            if ([folder respondsToSelector:idSel]) {
                long long cid = ((long long (*)(id, SEL))objc_msgSend)(folder, idSel);
                entry[@"channelID"] = @(cid);
            }
        } @catch (NSException *e) {}

        entry[@"handle"] = SpliceKit_storeHandle(folder);
        [results addObject:entry];
    }

    // Recurse into children (CHChannelFolder)
    @try {
        SEL childrenSel = NSSelectorFromString(@"children");
        if ([folder respondsToSelector:childrenSel]) {
            NSArray *children = ((id (*)(id, SEL))objc_msgSend)(folder, childrenSel);
            if ([children isKindOfClass:[NSArray class]]) {
                for (id child in children) {
                    SpliceKit_collectTitleText(child, results, depth + 1);
                }
            }
        }
    } @catch (NSException *e) {}
}

NSDictionary *SpliceKit_handleInspectorGetTitle(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) { result = @{@"error": @"No active timeline module"}; return; }

            id clip = nil;
            id effectStack = SpliceKit_getSelectedClipEffectStack(timeline, &clip);
            if (!clip) { result = @{@"error": @"No clips selected"}; return; }

            NSMutableDictionary *info = [NSMutableDictionary dictionary];
            info[@"class"] = NSStringFromClass([clip class]);
            @try {
                if ([clip respondsToSelector:@selector(displayName)]) {
                    id n = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName));
                    if (n) info[@"name"] = [n description];
                }
            } @catch (NSException *e) {}

            // Walk the generator's own effect for text channels first.
            // Motion titles: text is on clip.effect.channelFolder, not effectStack.visibleEffects.
            NSMutableArray *textChannels = [NSMutableArray array];
            NSMutableArray *effectNames = [NSMutableArray array];

            // Primary path: clip.effect (FFAnchoredEffectComponent)
            @try {
                SEL effectSel = NSSelectorFromString(@"effect");
                id genEffect = [clip respondsToSelector:effectSel]
                    ? ((id (*)(id, SEL))objc_msgSend)(clip, effectSel) : nil;
                if (genEffect) {
                    SEL cfSel = NSSelectorFromString(@"channelFolder");
                    id cf = [genEffect respondsToSelector:cfSel]
                        ? ((id (*)(id, SEL))objc_msgSend)(genEffect, cfSel) : nil;
                    if (cf) SpliceKit_collectTitleText(cf, textChannels, 0);
                }
            } @catch (NSException *e) {}

            // Fallback: effectStack.visibleEffects
            if (textChannels.count == 0 && effectStack) {
                @try {
                    SEL efSel = NSSelectorFromString(@"visibleEffects");
                    if ([effectStack respondsToSelector:efSel]) {
                        NSArray *effects = ((id (*)(id, SEL))objc_msgSend)(effectStack, efSel);
                        for (id effect in effects) {
                            NSString *efName = @"(unknown)";
                            @try {
                                if ([effect respondsToSelector:@selector(displayName)])
                                    efName = [((id (*)(id, SEL))objc_msgSend)(effect, @selector(displayName)) description];
                            } @catch (NSException *e) {}
                            [effectNames addObject:efName];

                            SEL cfSel = NSSelectorFromString(@"channelFolder");
                            if ([effect respondsToSelector:cfSel]) {
                                id cf = ((id (*)(id, SEL))objc_msgSend)(effect, cfSel);
                                if (cf) SpliceKit_collectTitleText(cf, textChannels, 0);
                            }
                        }
                    }
                } @catch (NSException *e) {}
            }

            info[@"effectNames"] = effectNames;
            info[@"textChannelCount"] = @(textChannels.count);

            NSMutableDictionary *res = [NSMutableDictionary dictionary];
            res[@"info"] = info;
            if (textChannels.count > 0) {
                res[@"textChannels"] = textChannels;
                // Convenience: surface first text channel's data at top level
                NSDictionary *first = textChannels.firstObject;
                if (first[@"text"]) res[@"text"] = first[@"text"];
                if (first[@"fontSize"]) res[@"fontSize"] = first[@"fontSize"];
                if (first[@"fontFamily"]) res[@"fontFamily"] = first[@"fontFamily"];
                if (first[@"fontName"]) res[@"fontName"] = first[@"fontName"];
            }
            result = res;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Title inspection failed"};
}

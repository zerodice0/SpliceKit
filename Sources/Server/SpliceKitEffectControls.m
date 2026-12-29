//
//  SpliceKitEffectControls.m
//  Lists every effect on an item, reads plugin schemas, and manages effects, masks and presets.
//

#import "SpliceKitParametersInternal.h"
#import "SpliceKitInspectorInternal.h"

typedef id (*SpliceKitNewEffect)(id, SEL, id) NS_RETURNS_RETAINED;

static NSString *SpliceKit_effectMetadata(SEL selector, NSString *effectID) {
    Class cls = objc_getClass("FFEffect");
    if (!effectID || ![cls respondsToSelector:selector]) return nil;
    return SpliceKit_jsonString(((id (*)(id, SEL, id))objc_msgSend)(cls, selector, effectID));
}

static NSDictionary *SpliceKit_effectRow(id effect, NSString *role, NSUInteger index) {
    NSString *effectID = SpliceKit_channelObject(effect, @selector(effectID)) ?: @"";
    NSMutableDictionary *row = [@{
        @"handle": SpliceKit_storeHandle(effect), @"role": role, @"effectID": effectID,
        @"name": SpliceKit_channelObject(effect, @selector(displayName)) ?: effectID,
        @"class": NSStringFromClass([effect class]),
        @"enabled": @(SpliceKit_channelBool(effect, @selector(enabled))),
    } mutableCopy];
    row[@"type"] = SpliceKit_effectMetadata(@selector(effectTypeForEffectID:), effectID);
    if ([role isEqualToString:@"filter"] || [role isEqualToString:@"masked"]) row[@"index"] = @(index);
    NSArray *masks = SpliceKit_channelArray(effect, @selector(masks));
    if (masks.count) {
        NSMutableArray *names = [NSMutableArray array];
        for (id mask in masks) {
            [names addObject:@{@"name": SpliceKit_channelObject(mask, @selector(displayName)) ?: @"",
                               @"class": NSStringFromClass([mask class])}];
        }
        row[@"masks"] = names;
    }
    return row;
}

static void SpliceKit_addStack(id stack, NSMutableArray *stacks) {
    if (stack && [stacks indexOfObjectIdenticalTo:stack] == NSNotFound) [stacks addObject:stack];
}

NSArray *SpliceKit_itemStacks(id item) {
    NSMutableArray *stacks = [NSMutableArray array];
    for (NSString *getter in @[@"videoEffects", @"audioEffects", @"effectStack"]) {
        SpliceKit_addStack(SpliceKit_channelObject(item, NSSelectorFromString(getter)), stacks);
    }
    // A clip keeps its media in component objects with stacks of their own.
    for (id component in SpliceKit_channelArray(item, @selector(containedItems))) {
        if ([component isKindOfClass:objc_getClass("FFAnchoredMediaComponent")] ||
            [component isKindOfClass:objc_getClass("FFAnchoredGeneratorComponent")]) {
            SpliceKit_addStack(SpliceKit_channelObject(component, @selector(effectStack)), stacks);
        }
    }
    return stacks;
}

// The built-in effects of a clip, such as transform and crop, exist only after their first use.
static NSArray *SpliceKit_missingBuiltIns(id stack) {
    NSMutableArray *missing = [NSMutableArray array];
    for (NSString *effectID in SpliceKit_channelArray(objc_getClass("FFEffectStack"), @selector(videoIntrinsicEffectIDs))) {
        if (((id (*)(id, SEL, id))objc_msgSend)(stack, @selector(intrinsicEffectWithID:), effectID)) continue;
        [missing addObject:@{@"effectID": effectID,
            @"name": SpliceKit_effectMetadata(@selector(displayNameForEffectID:), effectID) ?: effectID}];
    }
    return missing;
}

static NSDictionary *SpliceKit_stackRow(id item, id stack) {
    BOOL audio = stack == SpliceKit_channelObject(item, @selector(audioEffects));
    BOOL video = stack == SpliceKit_channelObject(item, @selector(videoEffects));
    id owner = SpliceKit_channelObject(stack, @selector(anchoredObject));
    // Settings on the media component apply before the clip's own, as in Open Clip.
    NSString *name = audio ? @"Audio" : video ? @"Video"
        : SpliceKit_channelBool(owner, @selector(hasVideo)) ? @"Video Media" : @"Audio Media";
    NSMutableDictionary *row = [@{@"handle": SpliceKit_storeHandle(stack), @"role": @"settings", @"name": name,
        @"class": NSStringFromClass([stack class]), @"effectID": @"",
        @"enabled": @((BOOL)!SpliceKit_channelBool(stack, @selector(userEffectsDisabled)))} mutableCopy];
    if ([name hasPrefix:@"Video"]) row[@"available"] = SpliceKit_missingBuiltIns(stack);
    return row;
}

static id SpliceKit_effectItem(NSDictionary *params, NSString **error) {
    NSString *handle = SpliceKit_jsonString(params[@"item"]);
    id item = handle ? SpliceKit_resolveHandle(handle) : SpliceKit_getSelectedTimelineItem(SpliceKit_getActiveTimelineModule());
    if ([item isKindOfClass:objc_getClass("FFAnchoredObject")]) return item;
    *error = handle ? @"The item handle is not valid" : @"Select a clip, or pass item (a clip handle)";
    return nil;
}

#pragma mark - effects.inspect

NSDictionary *SpliceKit_handleEffectsInspect(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil;
            id item = SpliceKit_effectItem(params, &error);
            if (!item) { result = @{@"error": error}; return; }
            NSMutableArray *rows = [NSMutableArray array];
            for (NSString *getter in @[@"effect", @"videoTransition", @"audioTransition"]) {
                id effect = SpliceKit_channelObject(item, NSSelectorFromString(getter));
                if ([effect isKindOfClass:objc_getClass("FFEffect")]) [rows addObject:SpliceKit_effectRow(effect, getter, 0)];
            }
            for (id stack in SpliceKit_itemStacks(item)) {
                [rows addObject:SpliceKit_stackRow(item, stack)];
                NSUInteger index = 0;
                for (id effect in SpliceKit_channelArray(stack, @selector(effects))) {
                    [rows addObject:SpliceKit_effectRow(effect, @"filter", index)];
                    // Adding a mask puts the effect inside a "masked effect", which holds the masks.
                    for (id inner in SpliceKit_channelArray(effect, @selector(innerEffects))) {
                        [rows addObject:SpliceKit_effectRow(inner, @"masked", index)];
                    }
                    index++;
                }
                for (id effect in SpliceKit_channelArray(stack, @selector(intrinsicEffects))) {
                    [rows addObject:SpliceKit_effectRow(effect, @"built-in", 0)];
                }
            }
            result = @{@"item": SpliceKit_storeHandle(item), @"effects": rows,
                       @"name": SpliceKit_channelObject(item, @selector(displayName)) ?: @""};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}

#pragma mark - effects.schema

// An Audio Unit that is not on a clip has no parameters until it runs.
static void SpliceKit_loadAudioUnitParameters(id effect) {
    Class cls = objc_getClass("FFAudioUnitEffect");
    if (![effect isKindOfClass:cls]) return;
    id unit = ((id (*)(id, SEL, id, BOOL))objc_msgSend)(
        cls, @selector(requestInProcessSharedAudioUnitForEffect:loadEffectState:), effect, NO);
    if (!unit) return;
    ((void (*)(id, SEL, id, id))objc_msgSend)(
        effect, @selector(createChannelsInFolder:usingMasterUnit:), SpliceKit_parameterRoot(effect), unit);
}

static NSDictionary *SpliceKit_readSchema(NSString *effectID, BOOL includeHidden) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @autoreleasepool {
            @try {
                Class cls = objc_getClass("FFEffect");
                NSString *type = SpliceKit_effectMetadata(@selector(effectTypeForEffectID:), effectID);
                if (!type) { result = @{@"error": @"No installed effect has that ID"}; return; }
                id effect = ((SpliceKitNewEffect)objc_msgSend)(cls, @selector(newEffectWithID:), effectID);
                if (!effect) { result = @{@"error": @"Final Cut Pro could not load the effect"}; return; }
                if ([effect respondsToSelector:@selector(setLoadsInForeground:)]) {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(effect, @selector(setLoadsInForeground:), YES);
                }
                SpliceKit_loadAudioUnitParameters(effect);
                if (!SpliceKit_loadEffect(effect, 20)) { result = @{@"error": @"The effect did not finish loading"}; return; }
                NSArray *rows = SpliceKit_describeParameters(effect, includeHidden, kCMTimeIndefinite);
                // A color correction holds its parameters in the effect inside its mask wrapper.
                id inner = SpliceKit_channelArray(effect, @selector(innerEffects)).firstObject;
                if (!rows.count && inner) rows = SpliceKit_describeParameters(inner, includeHidden, kCMTimeIndefinite);
                result = @{@"effectID": effectID, @"type": type, @"class": NSStringFromClass([effect class]),
                           @"name": SpliceKit_effectMetadata(@selector(displayNameForEffectID:), effectID) ?: effectID,
                           @"category": SpliceKit_effectMetadata(@selector(categoryForEffectID:), effectID) ?: @"",
                           @"parameters": rows, @"count": @(rows.count)};
            } @catch (NSException *e) {
                result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
            }
        }
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}

NSDictionary *SpliceKit_handleEffectsSchema(NSDictionary *params) {
    NSString *effectID = SpliceKit_jsonString(params[@"effectID"]);
    if (!effectID.length) return @{@"error": @"effectID (from effects.listAvailable) is required"};
    BOOL includeHidden = [params[@"hidden"] boolValue];
    NSDictionary *result = SpliceKit_readSchema(effectID, includeHidden);
    // While a plugin's process starts, Final Cut Pro loads its templates without the plugin's parameters.
    for (int retry = 0; retry < 3 && [result[@"class"] isEqual:@"FFMotionEffect"] && ![result[@"count"] intValue]; retry++) {
        [NSThread sleepForTimeInterval:0.5];
        result = SpliceKit_readSchema(effectID, includeHidden);
    }
    return result;
}

#pragma mark - effects.change

static NSString *SpliceKit_addMask(id stack, id effect, NSString *mask) {
    static NSDictionary *classes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        classes = @{@"shape": @"FFImprovedEllipseMask", @"color": @"FFIsolationMask", @"magnetic": @"FFSegmentationMask"};
    });
    Class cls = objc_getClass([classes[mask] UTF8String]);
    if (!cls) return @"mask must be shape, color, or magnetic";
    NSError *error = nil;
    void (^handler)(id) = ^(id added) {};
    BOOL added = ((BOOL (*)(id, SEL, id, Class, id, NSError **))objc_msgSend)(
        stack, @selector(operationAddMaskToEffect:maskClass:maskHandler:error:), effect, cls, handler, &error);
    return added ? nil : error.localizedDescription ?: @"Final Cut Pro could not add the mask";
}

static NSString *SpliceKit_addBuiltIn(id stack, NSString *requested) {
    NSString *effectID = nil;
    for (NSString *known in SpliceKit_channelArray(objc_getClass("FFEffectStack"), @selector(videoIntrinsicEffectIDs))) {
        NSString *name = SpliceKit_effectMetadata(@selector(displayNameForEffectID:), known) ?: @"";
        if ([known isEqualToString:requested ?: @""] || [name isEqualToString:requested ?: @""]) { effectID = known; break; }
    }
    if (!effectID) return @"effectID must be the ID or name of an effect listed under available in effects.inspect";
    id effect = ((id (*)(id, SEL, id, BOOL))objc_msgSend)(
        stack, @selector(intrinsicEffectWithID:createIfAbsent:), effectID, YES);
    return effect ? nil : @"Final Cut Pro cannot add this effect to the clip";
}

static NSString *SpliceKit_changeEffect(NSDictionary *params, NSString *action, id stack, id effect) {
    NSArray *effects = SpliceKit_channelArray(stack, @selector(effects));
    for (id listed in effects) {
        if ([SpliceKit_channelArray(listed, @selector(innerEffects)) indexOfObjectIdenticalTo:effect] != NSNotFound) effect = listed;
    }
    NSUInteger index = [effects indexOfObjectIdenticalTo:effect];
    if ([action isEqualToString:@"enable"] || [action isEqualToString:@"disable"]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(effect, @selector(setEnabled:), [action isEqualToString:@"enable"]);
        return nil;
    }
    if (index == NSNotFound) return @"Final Cut Pro does not allow this change to a built-in effect";
    if ([action isEqualToString:@"remove"]) {
        NSError *error = nil;
        BOOL removed = ((BOOL (*)(id, SEL, NSUInteger, NSError **))objc_msgSend)(
            stack, @selector(operationRemoveEffectAtIndex:error:), index, &error);
        return removed ? nil : error.localizedDescription ?: @"Final Cut Pro could not remove the effect";
    }
    if ([action isEqualToString:@"removeMask"]) {
        NSNumber *position = SpliceKit_jsonNumber(params[@"index"]);
        if (!position || position.integerValue < 0 ||
            position.unsignedIntegerValue >= SpliceKit_channelArray(effect, @selector(masks)).count) {
            return @"index is outside the list of masks";
        }
        NSError *error = nil;
        BOOL removed = ((BOOL (*)(id, SEL, NSUInteger, NSError **))objc_msgSend)(
            effect, @selector(operationRemoveMaskAtIndex:error:), position.unsignedIntegerValue, &error);
        return removed ? nil : error.localizedDescription ?: @"Final Cut Pro could not remove the mask";
    }
    if ([action isEqualToString:@"move"]) {
        NSNumber *destination = SpliceKit_jsonNumber(params[@"index"]);
        if (!destination || destination.integerValue < 0 || destination.unsignedIntegerValue >= effects.count) {
            return @"index is outside the list of effects";
        }
        NSUInteger section = 0, sectionIndex = 0;
        ((BOOL (*)(id, SEL, NSUInteger *, NSUInteger *, id))objc_msgSend)(
            stack, @selector(getSection:andIndexInSection:forEffect:), &section, &sectionIndex, effect);
        ((void (*)(id, SEL, id, NSUInteger, NSUInteger))objc_msgSend)(
            stack, @selector(moveEffects:toIndex:inSection:), @[effect], destination.unsignedIntegerValue, section);
        return nil;
    }
    return SpliceKit_addMask(stack, effect, SpliceKit_jsonString(params[@"mask"]) ?: @"");
}

NSDictionary *SpliceKit_handleEffectsChange(NSDictionary *params) {
    NSString *action = SpliceKit_jsonString(params[@"action"]);
    NSArray *actions = @[@"enable", @"disable", @"remove", @"move", @"addMask", @"removeMask", @"addBuiltIn"];
    if (![actions containsObject:action ?: @""]) {
        return @{@"error": [@"action must be one of: " stringByAppendingString:[actions componentsJoinedByString:@", "]]};
    }
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        NSString *error = nil;
        id effect = SpliceKit_parameterTarget(params, &error);
        id stack = SpliceKit_parameterStack(effect);
        BOOL builtIn = [action isEqualToString:@"addBuiltIn"];
        if (effect && (effect == stack) != builtIn) {
            error = builtIn ? @"addBuiltIn needs the handle of a settings row" : @"Clip settings cannot be changed as an effect";
        }
        if (!error) {
            error = SpliceKit_editParameters(effect, @"Change Effect", ^NSString *{
                if (builtIn) return SpliceKit_addBuiltIn(stack, SpliceKit_jsonString(params[@"effectID"]));
                return SpliceKit_changeEffect(params, action, stack, effect);
            });
        }
        result = error ? @{@"error": error} : @{@"status": @"ok", @"action": action};
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}

#pragma mark - effects.presets

static void SpliceKit_addPresetItems(NSMenu *menu, NSString *path, NSMutableArray *items) {
    for (NSMenuItem *item in menu.itemArray) {
        NSString *label = path.length ? [path stringByAppendingFormat:@"/%@", item.title] : item.title;
        if (item.submenu) SpliceKit_addPresetItems(item.submenu, label, items);
        else if (!item.isSeparatorItem && item.representedObject) [items addObject:@{@"label": label, @"item": item}];
    }
}

static NSArray *SpliceKit_presetItems(id effect) {
    Class controller = objc_getClass("FFAudioUnitEffectPresetMenuController");
    SEL populate = @selector(populateMenu:withSelectedEffects:);
    if (![effect isKindOfClass:objc_getClass("FFAudioUnitEffect")] || ![controller respondsToSelector:populate]) return nil;
    // The menu stays empty until the Audio Unit runs.
    static char client;
    ((id (*)(id, SEL, void *))objc_msgSend)(effect, @selector(requestMasterUnitForClient:), &client);
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    ((void (*)(id, SEL, id, id))objc_msgSend)(controller, populate, menu, @[effect]);
    NSMutableArray *items = [NSMutableArray array];
    SpliceKit_addPresetItems(menu, @"", items);
    return items;
}

static NSString *SpliceKit_applyPreset(id effect, NSMenuItem *item) {
    id preset = item.representedObject;
    if ([preset isKindOfClass:objc_getClass("FFAudioUnitEffectFactoryPresetInfo")]) {
        int identifier = ((int (*)(id, SEL))objc_msgSend)(preset, @selector(presetID));
        ((void (*)(id, SEL, int))objc_msgSend)(effect, @selector(setFactoryPreset:), identifier);
        return nil;
    }
    if ([preset isKindOfClass:objc_getClass("FFAudioUnitEffectFilePresetInfo")]) {
        NSString *path = SpliceKit_channelObject(preset, @selector(presetPath));
        NSUInteger type = ((NSUInteger (*)(id, SEL))objc_msgSend)(preset, @selector(presetType));
        ((void (*)(id, SEL, id, NSUInteger, id))objc_msgSend)(
            effect, @selector(setFilePresetPath:filePresetType:withFullPath:), path, type, nil);
        return nil;
    }
    if ([preset isKindOfClass:[NSNumber class]] && [preset intValue] == 0) {
        id fallback = SpliceKit_channelObject(effect, @selector(defaultPreset));
        ((void (*)(id, SEL, id))objc_msgSend)(effect, @selector(switchToPreset:), fallback);
        return nil;
    }
    return @"This menu item is not a preset";
}

NSDictionary *SpliceKit_handleEffectsPresets(NSDictionary *params) {
    NSString *wanted = SpliceKit_jsonString(params[@"preset"]);
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil;
            id effect = SpliceKit_parameterTarget(params, &error);
            NSArray *items = effect ? SpliceKit_presetItems(effect) : nil;
            if (!items) { result = @{@"error": error ?: @"Only Audio Unit effects have a preset menu"}; return; }
            NSMutableArray *rows = [NSMutableArray array];
            NSMutableArray *matches = [NSMutableArray array];
            for (NSDictionary *entry in items) {
                NSMenuItem *item = entry[@"item"];
                if ([item.representedObject isKindOfClass:[NSNumber class]] && [item.representedObject intValue]) continue;
                [rows addObject:@{@"label": entry[@"label"], @"selected": @(item.state == NSControlStateValueOn)}];
                if (wanted && ([entry[@"label"] caseInsensitiveCompare:wanted] == NSOrderedSame ||
                               [item.title caseInsensitiveCompare:wanted] == NSOrderedSame)) [matches addObject:item];
            }
            if (!wanted) { result = @{@"presets": rows, @"count": @(rows.count)}; return; }
            if (matches.count != 1) {
                result = @{@"error": matches.count ? @"Several presets have that name. Use the full label."
                                                   : @"No preset has that name"};
                return;
            }
            error = SpliceKit_editParameters(effect, @"Apply Preset", ^NSString *{
                return SpliceKit_applyPreset(effect, matches[0]);
            });
            result = error ? @{@"error": error} : @{@"status": @"ok", @"preset": wanted};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}

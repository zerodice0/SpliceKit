//
//  SpliceKitMixerPanelEffects.m
//  Builds the faders' audio-effects menus and handles bus effect actions.
//

#import "SpliceKitMixerPanelInternal.h"

@implementation SpliceKitMixerPanel (Effects)

- (NSArray<NSDictionary *> *)availableAudioEffects {
    if (self.audioEffectCache.count > 0) return self.audioEffectCache;

    NSDictionary *result = SpliceKit_handleEffectsListAvailable(@{@"type": @"audio"});
    if (result[@"error"]) {
        SpliceKit_log(@"[Mixer] Audio effect list failed: %@", result[@"error"]);
        self.audioEffectCache = @[];
        return self.audioEffectCache;
    }

    NSArray *effects = [result[@"effects"] isKindOfClass:[NSArray class]] ? result[@"effects"] : @[];
    self.audioEffectCache = effects;
    return self.audioEffectCache;
}

- (void)addAudioEffectItems:(NSArray<NSDictionary *> *)effects
                     toMenu:(NSMenu *)menu
                 faderIndex:(NSInteger)faderIndex
                       role:(NSString *)role {
    for (NSDictionary *effect in effects) {
        NSString *name = [effect[@"name"] isKindOfClass:[NSString class]] ? effect[@"name"] : @"Unknown";
        NSString *effectID = [effect[@"effectID"] isKindOfClass:[NSString class]] ? effect[@"effectID"] : @"";
        if (effectID.length == 0) continue;

        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:name
                                                      action:@selector(applyAudioEffectFromMenu:)
                                               keyEquivalent:@""];
        item.target = self;
        item.representedObject = @{
            @"index": @(faderIndex),
            @"role": role ?: @"",
            @"effectID": effectID,
            @"name": name,
        };
        [menu addItem:item];
    }
}

- (void)addCurrentBusEffectItemsForFader:(SpliceKitFaderView *)target toMenu:(NSMenu *)menu {
    if (target.state.busEffects.count == 0) return;

    NSMenuItem *heading = [[NSMenuItem alloc] initWithTitle:@"Current Effects" action:nil keyEquivalent:@""];
    heading.enabled = NO;
    [menu addItem:heading];

    for (NSDictionary *effect in target.state.busEffects) {
        NSNumber *effectIndex = [effect[@"index"] isKindOfClass:[NSNumber class]] ? effect[@"index"] : nil;
        if (!effectIndex) continue;

        NSString *name = [effect[@"name"] isKindOfClass:[NSString class]] ? effect[@"name"] : @"Effect";
        BOOL enabled = ![effect[@"enabled"] isKindOfClass:[NSNumber class]] || [effect[@"enabled"] boolValue];
        NSString *title = enabled ? name : [NSString stringWithFormat:@"%@ (off)", name];
        NSString *targetName = [effect[@"targetName"] isKindOfClass:[NSString class]] ? effect[@"targetName"] : @"";
        if (target.state.busObjectCount > 1 && targetName.length > 0) {
            title = [NSString stringWithFormat:@"%@ - %@", title, targetName];
        }

        NSMenuItem *effectItem = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
        NSMenu *effectMenu = [[NSMenu alloc] initWithTitle:title];
        effectMenu.autoenablesItems = NO;
        NSMutableDictionary *payload = [@{
            @"index": @(target.state.index),
            @"role": target.state.role ?: @"",
            @"effectIndex": effectIndex,
            @"name": name,
            @"enabled": @(enabled),
        } mutableCopy];
        NSString *busEffectID = [effect[@"busEffectID"] isKindOfClass:[NSString class]] ? effect[@"busEffectID"] : @"";
        NSString *effectHandle = [effect[@"handle"] isKindOfClass:[NSString class]] ? effect[@"handle"] : @"";
        NSString *effectStackHandle = [effect[@"effectStackHandle"] isKindOfClass:[NSString class]] ? effect[@"effectStackHandle"] : @"";
        if (busEffectID.length > 0) payload[@"busEffectID"] = busEffectID;
        if (effectHandle.length > 0) payload[@"effectHandle"] = effectHandle;
        if (effectStackHandle.length > 0) payload[@"effectStackHandle"] = effectStackHandle;

        NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:@"Open Editor"
                                                          action:@selector(openAudioBusEffectFromMenu:)
                                                   keyEquivalent:@""];
        openItem.target = self;
        openItem.representedObject = payload;
        [effectMenu addItem:openItem];

        NSMenuItem *toggleItem = [[NSMenuItem alloc] initWithTitle:(enabled ? @"Disable" : @"Enable")
                                                            action:@selector(toggleAudioBusEffectFromMenu:)
                                                     keyEquivalent:@""];
        toggleItem.target = self;
        toggleItem.representedObject = payload;
        [effectMenu addItem:toggleItem];

        [effectMenu addItem:[NSMenuItem separatorItem]];
        NSMenuItem *removeItem = [[NSMenuItem alloc] initWithTitle:@"Remove"
                                                            action:@selector(removeAudioBusEffectFromMenu:)
                                                     keyEquivalent:@""];
        removeItem.target = self;
        removeItem.representedObject = payload;
        [effectMenu addItem:removeItem];

        effectItem.submenu = effectMenu;
        [menu addItem:effectItem];
    }
    [menu addItem:[NSMenuItem separatorItem]];
}

- (void)showAudioEffectsForFaderIndex:(NSInteger)faderIndex {
    if (faderIndex < 0 || faderIndex >= (NSInteger)self.faderViews.count) return;
    SpliceKitFaderView *target = self.faderViews[faderIndex];
    if (!target.state.isActive || target.state.isMaster) return;

    NSString *role = target.state.role ?: @"";
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Audio Effects"];
    menu.autoenablesItems = NO;

    BOOL hasSharedBus = ![target.state.busKind isEqualToString:@"none"] && target.state.busObjectCount > 0;
    if (!hasSharedBus) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"No shared bus available for this fader"
                                                      action:nil
                                               keyEquivalent:@""];
        item.enabled = NO;
        [menu addItem:item];
    } else {
        [self addCurrentBusEffectItemsForFader:target toMenu:menu];

        NSArray<NSDictionary *> *effects = [self availableAudioEffects];
        if (effects.count == 0) {
            NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"No audio effects found"
                                                          action:nil
                                                   keyEquivalent:@""];
            item.enabled = NO;
            [menu addItem:item];
        } else {
            NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *effectsByCategory = [NSMutableDictionary dictionary];
            for (NSDictionary *effect in effects) {
                NSString *category = [effect[@"category"] isKindOfClass:[NSString class]] ? effect[@"category"] : @"";
                if (category.length == 0) category = @"Audio";
                NSMutableArray *bucket = effectsByCategory[category];
                if (!bucket) {
                    bucket = [NSMutableArray array];
                    effectsByCategory[category] = bucket;
                }
                [bucket addObject:effect];
            }

            NSArray<NSString *> *categories = [[effectsByCategory allKeys] sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
            if (categories.count <= 1) {
                [self addAudioEffectItems:effects toMenu:menu faderIndex:faderIndex role:role];
            } else {
                NSMenuItem *addItem = [[NSMenuItem alloc] initWithTitle:@"Add Audio Effect" action:nil keyEquivalent:@""];
                NSMenu *addMenu = [[NSMenu alloc] initWithTitle:@"Add Audio Effect"];
                addMenu.autoenablesItems = NO;
                for (NSString *category in categories) {
                    NSArray<NSDictionary *> *categoryEffects = effectsByCategory[category];
                    NSMenuItem *categoryItem = [[NSMenuItem alloc] initWithTitle:category action:nil keyEquivalent:@""];
                    NSMenu *submenu = [[NSMenu alloc] initWithTitle:category];
                    submenu.autoenablesItems = NO;
                    [self addAudioEffectItems:categoryEffects toMenu:submenu faderIndex:faderIndex role:role];
                    categoryItem.submenu = submenu;
                    [addMenu addItem:categoryItem];
                }
                addItem.submenu = addMenu;
                [menu addItem:addItem];
            }
        }
    }

    [menu popUpMenuPositioningItem:nil
                        atLocation:NSMakePoint(0, NSHeight(target.effectButton.bounds) + 2.0)
                            inView:target.effectButton];
}

- (void)applyAudioEffectFromMenu:(NSMenuItem *)sender {
    NSDictionary *payload = [sender.representedObject isKindOfClass:[NSDictionary class]]
        ? sender.representedObject
        : nil;
    NSString *effectID = [payload[@"effectID"] isKindOfClass:[NSString class]] ? payload[@"effectID"] : @"";
    NSString *role = [payload[@"role"] isKindOfClass:[NSString class]] ? payload[@"role"] : @"";
    NSNumber *indexNumber = [payload[@"index"] isKindOfClass:[NSNumber class]] ? payload[@"index"] : nil;
    if (effectID.length == 0 || (role.length == 0 && !indexNumber)) return;

    NSMutableDictionary *params = [@{@"effectID": effectID} mutableCopy];
    if (role.length > 0) {
        params[@"role"] = role;
    } else if (indexNumber) {
        params[@"index"] = indexNumber;
    }

    NSDictionary *result = SpliceKit_handleMixerApplyBusEffect(params);
    if (result[@"error"]) {
        SpliceKit_log(@"[Mixer] Add audio bus effect failed: %@", result[@"error"]);
        NSBeep();
        return;
    }

    SpliceKit_log(@"[Mixer] Added audio bus effect %@ to %@",
                  payload[@"name"] ?: effectID,
                  role.length > 0 ? role : [NSString stringWithFormat:@"fader %@", indexNumber]);
    [self updateMixerState];
}

- (NSMutableDictionary *)busEffectParamsFromMenuPayload:(NSDictionary *)payload {
    NSString *role = [payload[@"role"] isKindOfClass:[NSString class]] ? payload[@"role"] : @"";
    NSNumber *indexNumber = [payload[@"index"] isKindOfClass:[NSNumber class]] ? payload[@"index"] : nil;
    NSNumber *effectIndex = [payload[@"effectIndex"] isKindOfClass:[NSNumber class]] ? payload[@"effectIndex"] : nil;
    NSString *busEffectID = [payload[@"busEffectID"] isKindOfClass:[NSString class]] ? payload[@"busEffectID"] : @"";
    NSString *effectHandle = [payload[@"effectHandle"] isKindOfClass:[NSString class]] ? payload[@"effectHandle"] : @"";
    NSString *effectStackHandle = [payload[@"effectStackHandle"] isKindOfClass:[NSString class]] ? payload[@"effectStackHandle"] : @"";
    if (!effectIndex && effectHandle.length == 0 && busEffectID.length == 0) return nil;
    if (effectHandle.length == 0 && busEffectID.length == 0 && role.length == 0 && !indexNumber) return nil;

    NSMutableDictionary *params = [NSMutableDictionary dictionary];
    if (effectIndex) params[@"effectIndex"] = effectIndex;
    if (busEffectID.length > 0) params[@"busEffectID"] = busEffectID;
    if (effectHandle.length > 0) params[@"effectHandle"] = effectHandle;
    if (effectStackHandle.length > 0) params[@"effectStackHandle"] = effectStackHandle;
    if (role.length > 0) {
        params[@"role"] = role;
    } else if (indexNumber) {
        params[@"index"] = indexNumber;
    }
    return params;
}

- (void)openAudioBusEffectFromMenu:(NSMenuItem *)sender {
    NSDictionary *payload = [sender.representedObject isKindOfClass:[NSDictionary class]]
        ? sender.representedObject
        : nil;
    NSMutableDictionary *params = [self busEffectParamsFromMenuPayload:payload];
    if (!params) return;

    NSDictionary *result = SpliceKit_handleMixerOpenBusEffect(params);
    if (result[@"error"]) {
        SpliceKit_log(@"[Mixer] Open audio bus effect failed: %@", result[@"error"]);
        NSBeep();
    }
}

- (void)toggleAudioBusEffectFromMenu:(NSMenuItem *)sender {
    NSDictionary *payload = [sender.representedObject isKindOfClass:[NSDictionary class]]
        ? sender.representedObject
        : nil;
    NSMutableDictionary *params = [self busEffectParamsFromMenuPayload:payload];
    if (!params) return;

    BOOL enabled = ![payload[@"enabled"] boolValue];
    params[@"enabled"] = @(enabled);
    NSDictionary *result = SpliceKit_handleMixerSetBusEffectEnabled(params);
    if (result[@"error"]) {
        SpliceKit_log(@"[Mixer] Toggle audio bus effect failed: %@", result[@"error"]);
        NSBeep();
        return;
    }
    [self updateMixerState];
}

- (void)removeAudioBusEffectFromMenu:(NSMenuItem *)sender {
    NSDictionary *payload = [sender.representedObject isKindOfClass:[NSDictionary class]]
        ? sender.representedObject
        : nil;
    NSMutableDictionary *params = [self busEffectParamsFromMenuPayload:payload];
    if (!params) return;

    NSDictionary *result = SpliceKit_handleMixerRemoveBusEffect(params);
    if (result[@"error"]) {
        SpliceKit_log(@"[Mixer] Remove audio bus effect failed: %@", result[@"error"]);
        NSBeep();
        return;
    }
    [self updateMixerState];
}

- (void)notifyEffectsChangedForFader:(SpliceKitFaderView *)fv {
    NSString *effectStackHandle = [self currentUndoEffectStackHandleForFader:fv];
    if (!effectStackHandle) return;

    id effectStack = SpliceKit_resolveHandle(effectStackHandle);
    if (!effectStack) return;

    @try {
        SEL notifySel = NSSelectorFromString(@"postEffectsChangedNotification");
        if ([effectStack respondsToSelector:notifySel]) {
            ((void (*)(id, SEL))objc_msgSend)(effectStack, notifySel);
        }
    } @catch (NSException *e) {}
}

@end

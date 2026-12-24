//
//  SpliceKitEffects.m
//  Effect discovery, browsing and applying, and title and generator insertion.
//

#import "SpliceKitServerInternal.h"

#pragma mark - Effect Discovery
NSDictionary *SpliceKit_handleEffectList(NSDictionary *params) {
    NSString *filter = params[@"filter"];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline"};
                return;
            }

            // Get the sequence's effect registry via the sequence
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) {
                result = @{@"error": @"No sequence"};
                return;
            }

            // Try to get effects from the FFEffectRegistry
            Class registryClass = objc_getClass("FFEffectRegistry");
            if (!registryClass) {
                result = @{@"error": @"FFEffectRegistry class not found"};
                return;
            }

            // Get the shared registry
            SEL regSel = NSSelectorFromString(@"registry:");
            id registry = nil;
            if ([registryClass respondsToSelector:regSel]) {
                registry = ((id (*)(id, SEL, id))objc_msgSend)((id)registryClass, regSel, nil);
            }
            if (!registry) {
                // Try alternate: sharedRegistry
                SEL sharedSel = NSSelectorFromString(@"sharedRegistry");
                if ([registryClass respondsToSelector:sharedSel]) {
                    registry = ((id (*)(id, SEL))objc_msgSend)((id)registryClass, sharedSel);
                }
            }

            if (registry) {
                NSString *h = SpliceKit_storeHandle(registry);
                result = @{@"handle": h, @"class": NSStringFromClass([registry class]),
                           @"message": @"Use get_object_property to explore the registry"};
            } else {
                result = @{@"error": @"Could not get FFEffectRegistry instance"};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

NSDictionary *SpliceKit_handleGetClipEffects(NSDictionary *params) {
    NSString *clipHandle = params[@"handle"];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id clip = nil;
            if (clipHandle) {
                clip = SpliceKit_resolveHandle(clipHandle);
            }

            if (!clip) {
                // Get first selected clip
                id timeline = SpliceKit_getActiveTimelineModule();
                if (!timeline) { result = @{@"error": @"No timeline"}; return; }

                SEL selSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
                if ([timeline respondsToSelector:selSel]) {
                    id selected = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timeline, selSel, NO, NO);
                    if ([selected respondsToSelector:@selector(firstObject)]) {
                        clip = ((id (*)(id, SEL))objc_msgSend)(selected, @selector(firstObject));
                    }
                }
            }

            if (!clip) { result = @{@"error": @"No clip found (provide handle or select a clip)"}; return; }

            NSMutableDictionary *info = [NSMutableDictionary dictionary];
            info[@"clipClass"] = NSStringFromClass([clip class]);
            if ([clip respondsToSelector:@selector(displayName)]) {
                info[@"clipName"] = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName)) ?: @"";
            }

            // Get effect stack
            SEL esSel = @selector(effectStack);
            if ([clip respondsToSelector:esSel]) {
                id effectStack = ((id (*)(id, SEL))objc_msgSend)(clip, esSel);
                if (effectStack) {
                    NSString *esHandle = SpliceKit_storeHandle(effectStack);
                    info[@"effectStackHandle"] = esHandle;
                    info[@"effectStackClass"] = NSStringFromClass([effectStack class]);
                    info[@"effectStackDescription"] = [[effectStack description] substringToIndex:
                        MIN((NSUInteger)500, [[effectStack description] length])];
                }
            }

            // Try to get effects array
            SEL efSel = NSSelectorFromString(@"effects");
            if ([clip respondsToSelector:efSel]) {
                id effects = ((id (*)(id, SEL))objc_msgSend)(clip, efSel);
                if ([effects isKindOfClass:[NSArray class]]) {
                    NSMutableArray *efList = [NSMutableArray array];
                    for (id effect in (NSArray *)effects) {
                        NSMutableDictionary *ef = [NSMutableDictionary dictionary];
                        ef[@"class"] = NSStringFromClass([effect class]);
                        if ([effect respondsToSelector:@selector(displayName)]) {
                            ef[@"name"] = ((id (*)(id, SEL))objc_msgSend)(effect, @selector(displayName)) ?: @"";
                        }
                        if ([effect respondsToSelector:@selector(effectID)]) {
                            ef[@"effectID"] = ((id (*)(id, SEL))objc_msgSend)(effect, @selector(effectID)) ?: @"";
                        }
                        NSString *efHandle = SpliceKit_storeHandle(effect);
                        ef[@"handle"] = efHandle;
                        [efList addObject:ef];
                    }
                    info[@"effects"] = efList;
                    info[@"effectCount"] = @([(NSArray *)effects count]);
                }
            }

            result = info;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

#pragma mark - Effects Browse & Apply Handlers
//
// Browse and apply FCP's effect library (376+ transitions, 200+ filters, generators,
// titles, audio effects). We query the effect registry at runtime and apply effects
// through FCP's pasteboard + drag infrastructure.
//
static NSString *SpliceKit_normalizeEffectListFilter(NSString *lowercase) {
    NSMutableString *normalized = [NSMutableString stringWithCapacity:lowercase.length];
    for (NSUInteger i = 0; i < lowercase.length; i++) {
        unichar c = [lowercase characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) [normalized appendFormat:@"%C", c];
    }
    return normalized;
}

// Generalized handler that lists effects filtered by type(s)
NSDictionary *SpliceKit_handleEffectsListAvailable(NSDictionary *params) {
    NSString *filter = params[@"filter"];
    NSString *typeFilter = params[@"type"]; // "filter", "transition", "generator", "title", "audio", or nil for all
    if (filter && ![filter isKindOfClass:[NSString class]]) return @{@"error": @"filter must be a string"};
    if (typeFilter && ![typeFilter isKindOfClass:[NSString class]]) return @{@"error": @"type must be a string"};
    NSString *lowerFilter = filter.lowercaseString;
    NSString *normalizedFilter = lowerFilter.length > 0 ? SpliceKit_normalizeEffectListFilter(lowerFilter) : nil;

    // Map friendly type names to internal type strings only for a typed query.
    NSString *internalType = typeFilter ? @{
        @"filter":     @"effect.video.filter",
        @"transition": @"effect.video.transition",
        @"generator":  @"effect.video.generator",
        @"title":      @"effect.video.title",
        @"audio":      @"effect.audio.effect",
    }[typeFilter.lowercaseString] : nil;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            Class ffEffect = objc_getClass("FFEffect");
            if (!ffEffect) { result = @{@"error": @"FFEffect class not found"}; return; }

            id allIDs = ((id (*)(id, SEL))objc_msgSend)((id)ffEffect, @selector(userVisibleEffectIDs));
            if (!allIDs) { result = @{@"error": @"No effect IDs returned"}; return; }

            SEL typeSel = @selector(effectTypeForEffectID:);
            SEL nameSel = @selector(displayNameForEffectID:);
            SEL catSel = @selector(categoryForEffectID:);

            NSMutableArray *effects = [NSMutableArray array];

            for (NSString *effectID in allIDs) {
                @autoreleasepool {
                    id type = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, typeSel, effectID);
                    if (![type isKindOfClass:[NSString class]]) continue;
                    NSString *typeStr = (NSString *)type;

                    // Filter by type if requested
                    if (internalType && ![typeStr isEqualToString:internalType]) continue;

                    // Skip transitions if no type filter (they have their own handler)
                    if (!typeFilter && [typeStr isEqualToString:@"effect.video.transition"]) continue;

                    id name = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, nameSel, effectID);
                    id category = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, catSel, effectID);

                    NSString *displayName = [name isKindOfClass:[NSString class]] ? (NSString *)name : @"Unknown";
                    NSString *catName = [category isKindOfClass:[NSString class]] ? (NSString *)category : @"";

                    if (lowerFilter.length > 0) {
                        NSString *lowerName = displayName.lowercaseString;
                        if (![lowerName containsString:lowerFilter]) {
                            NSString *lowerCategory = catName.lowercaseString;
                            if (![lowerCategory containsString:lowerFilter] &&
                                ![SpliceKit_normalizeEffectListFilter(lowerName) containsString:normalizedFilter] &&
                                ![SpliceKit_normalizeEffectListFilter(lowerCategory) containsString:normalizedFilter]) continue;
                        }
                    }

                    NSString *friendlyType = @"filter";
                    if ([typeStr isEqualToString:@"effect.video.generator"]) friendlyType = @"generator";
                    else if ([typeStr isEqualToString:@"effect.video.title"]) friendlyType = @"title";
                    else if ([typeStr isEqualToString:@"effect.audio.effect"]) friendlyType = @"audio";
                    else if ([typeStr isEqualToString:@"effect.video.transition"]) friendlyType = @"transition";

                    [effects addObject:@{
                        @"name": displayName,
                        @"effectID": effectID,
                        @"category": catName,
                        @"type": friendlyType,
                    }];
                }
            }

            result = @{@"effects": effects, @"count": @(effects.count)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    [result[@"effects"] sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] compare:b[@"name"]];
    }];
    return result ?: @{@"error": @"Failed to list effects"};
}

static NSString *SpliceKit_normalizedEffectName(NSString *name) {
    static NSRegularExpression *separators;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        separators = [NSRegularExpression regularExpressionWithPattern:@"[^\\p{L}\\p{M}\\p{N}]+"
                                                               options:0 error:NULL];
    });
    NSString *lower = [name.lowercaseString stringByReplacingOccurrencesOfString:@"&" withString:@"and"];
    return [separators stringByReplacingMatchesInString:lower options:0
                                                 range:NSMakeRange(0, lower.length) withTemplate:@""];
}

static BOOL SpliceKit_effectNameMatchesCategory(NSString *name, NSString *displayName, NSString *category) {
    if ([category.lowercaseString hasSuffix:@".localized"]) {
        category = [category substringToIndex:category.length - @".localized".length];
    }
    NSString *normalizedCategory = SpliceKit_normalizedEffectName(category);
    return normalizedCategory.length && name.length == displayName.length + normalizedCategory.length &&
        (([name hasPrefix:displayName] && [name hasSuffix:normalizedCategory]) ||
         ([name hasPrefix:normalizedCategory] && [name hasSuffix:displayName]));
}

static NSDictionary *SpliceKit_effectDescriptorForID(Class ffEffect,
                                                     NSString *effectID,
                                                     NSString *requiredType) {
    id typeObj = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, @selector(effectTypeForEffectID:), effectID);
    NSString *type = [typeObj isKindOfClass:[NSString class]] ? typeObj : @"";
    if (requiredType && ![type isEqualToString:requiredType]) {
        return @{@"error": [NSString stringWithFormat:@"Effect '%@' is type '%@', expected '%@'",
                            effectID, type.length ? type : @"unknown", requiredType]};
    }

    id name = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, @selector(displayNameForEffectID:), effectID);
    id category = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, @selector(categoryForEffectID:), effectID);
    return @{
        @"effectID": effectID,
        @"name": [name isKindOfClass:[NSString class]] ? name : effectID,
        @"category": [category isKindOfClass:[NSString class]] ? category : @"",
        @"type": type,
    };
}

NSDictionary *SpliceKit_resolveEffectDescriptor(NSString *effectID,
                                                       NSString *name,
                                                       SpliceKitEffectScope scope) {
    if ((effectID && ![effectID isKindOfClass:[NSString class]]) ||
        (!effectID && name && ![name isKindOfClass:[NSString class]])) {
        return @{@"error": @"effectID or name must be a string"};
    }
    if (!effectID && !name.length) {
        return @{@"error": @"effectID or name parameter required"};
    }

    Class ffEffect = objc_getClass("FFEffect");
    if (!ffEffect) return @{@"error": @"FFEffect class not found"};
    NSString *audioType = @"effect.audio.effect";
    NSString *requiredType = scope == SpliceKitEffectScopeTransition ? @"effect.video.transition" :
                             scope == SpliceKitEffectScopeAudioBus ? audioType : nil;
    if (effectID) return SpliceKit_effectDescriptorForID(ffEffect, effectID,
        scope == SpliceKitEffectScopeAudioBus ? requiredType : nil);

    id allIDs = ((id (*)(id, SEL))objc_msgSend)((id)ffEffect, @selector(userVisibleEffectIDs));
    if (!allIDs) return @{@"error": @"No effect IDs returned"};

    NSString *lowerName = name.lowercaseString;
    NSString *normalizedName = SpliceKit_normalizedEffectName(name);
    BOOL include360 = [lowerName containsString:@"360"];
    enum SpliceKitEffectMatchRank { Exact, Normalized, WithCategory, Substring, NoMatch };
    enum SpliceKitEffectMatchRank bestRank = NoMatch;
    BOOL bestBuiltIn = NO;
    BOOL bestVideo = NO;
    NSString *bestID = nil;
    NSString *matchedTemplateKind = nil;
    NSMutableArray<NSString *> *partialNames = nil;
    NSUInteger partialCount = 0;
    for (NSString *eid in allIDs) {
        @autoreleasepool {
            id type = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, @selector(effectTypeForEffectID:), eid);
            BOOL video = [@"effect.video.filter" isEqual:type];
            BOOL allowed = requiredType ? [requiredType isEqual:type] : video || [audioType isEqual:type];
            NSString *templateKind = nil;
            if (!allowed) {
                if (scope != SpliceKitEffectScopeClip || bestID || matchedTemplateKind) continue;
                if ([@"effect.video.title" isEqual:type]) templateKind = @"title";
                else if ([@"effect.video.generator" isEqual:type]) templateKind = @"generator";
                else continue;
            }

            id display = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, @selector(displayNameForEffectID:), eid);
            if (![display isKindOfClass:[NSString class]]) continue;
            NSString *lowerDisplay = [display lowercaseString];
            BOOL exact = [lowerDisplay isEqualToString:lowerName];
            if (templateKind) {
                if (exact) matchedTemplateKind = templateKind;
                continue;
            }

            BOOL builtIn = [eid hasPrefix:@"..."] || [eid hasPrefix:@"/"];
            enum SpliceKitEffectMatchRank rank = NoMatch;
            if (exact) {
                if (builtIn && (video || requiredType)) {
                    return SpliceKit_effectDescriptorForID(ffEffect, eid, requiredType);
                }
                rank = Exact;
            } else {
                if (bestRank == Exact || !normalizedName.length) continue;
                NSString *normalizedDisplay = SpliceKit_normalizedEffectName(display);
                if ([normalizedDisplay isEqualToString:normalizedName]) {
                    rank = Normalized;
                } else if (bestRank >= WithCategory && normalizedDisplay.length &&
                           normalizedDisplay.length < normalizedName.length &&
                           ([normalizedName hasPrefix:normalizedDisplay] || [normalizedName hasSuffix:normalizedDisplay])) {
                    id category = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, @selector(categoryForEffectID:), eid);
                    if ([category isKindOfClass:[NSString class]] &&
                        SpliceKit_effectNameMatchesCategory(normalizedName, normalizedDisplay, category)) {
                        rank = WithCategory;
                    }
                }
                if (rank == NoMatch && bestRank >= Substring && [lowerDisplay containsString:lowerName] &&
                    (include360 || ![lowerDisplay containsString:@"360"])) {
                    if (bestRank == Substring && video != bestVideo) {
                        if (!video) continue;
                        partialCount = 0;
                        [partialNames removeAllObjects];
                    }
                    rank = Substring;
                    partialCount++;
                    if (!partialNames) partialNames = [NSMutableArray arrayWithCapacity:10];
                    if (partialNames.count < 10) [partialNames addObject:display];
                }
            }

            BOOL preferred = video != bestVideo ? video : builtIn && !bestBuiltIn;
            if (rank != NoMatch && (rank < bestRank || (rank == bestRank && preferred))) {
                bestRank = rank;
                bestBuiltIn = builtIn;
                bestVideo = video;
                bestID = eid;
            }
        }
    }

    if (bestRank == Substring && partialCount > 1) {
        return @{@"error": [NSString stringWithFormat:@"Ambiguous effect name '%@': %@%@",
            name, [partialNames componentsJoinedByString:@", "], partialCount > partialNames.count ? @", …" : @""]};
    }
    if (bestID) return SpliceKit_effectDescriptorForID(ffEffect, bestID, requiredType);
    if (matchedTemplateKind) {
        return @{@"error": [NSString stringWithFormat:@"'%@' is a %@, not a clip effect. Use titles.insert.",
                            name, matchedTemplateKind]};
    }
    NSString *kind = scope == SpliceKitEffectScopeTransition ? @"transition" : @"effect";
    return @{@"error": [NSString stringWithFormat:@"No %@ found matching '%@'", kind, name]};
}

BOOL SpliceKit_executeAddEffectCommand(NSString *effectID, NSArray *items, NSString **error) {
    Class commandClass = objc_getClass("FFAddEffectCommand");
    Class managerClass = objc_getClass("PESelectionManager");
    if (!commandClass || !managerClass) {
        *error = @"FFAddEffectCommand or PESelectionManager not found";
        return NO;
    }

    typedef id (*InitSend)(id NS_RELEASES_ARGUMENT, SEL, id, id) NS_RETURNS_RETAINED;
    id command = ((InitSend)objc_msgSend)([commandClass alloc], NSSelectorFromString(@"initWithEffectID:items:"),
                                         effectID, items);
    id manager = ((id (*)(id, SEL))objc_msgSend)((id)managerClass, @selector(defaultSelectionManager));
    id context = ((id (*)(id, SEL))objc_msgSend)(manager, @selector(timelineContext));
    if (context) ((void (*)(id, SEL, id))objc_msgSend)(command, @selector(setContext:), context);
    return ((BOOL (*)(id, SEL))objc_msgSend)(command, @selector(execute));
}

NSDictionary *SpliceKit_handleEffectsApply(NSDictionary *params) {
    NSString *effectID = params[@"effectID"];
    NSString *name = params[@"name"];

    if (!effectID && !name) {
        return @{@"error": @"effectID or name parameter required"};
    }

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            NSDictionary *effect = SpliceKit_resolveEffectDescriptor(effectID, name, SpliceKitEffectScopeClip);
            if (effect[@"error"]) { result = effect; return; }
            NSString *resolvedID = effect[@"effectID"];
            Class ffEffect = objc_getClass("FFEffect");

            // Get effect class for selected items lookup
            id effectClass = ((id (*)(id, SEL, id))objc_msgSend)(
                (id)ffEffect, @selector(classForEffectID:), resolvedID);

            // Get selected items from the media browser container module
            // or fall back to timeline selection
            id app = [NSApplication sharedApplication];
            id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));

            // Try to get the browser module to find selected items
            SEL browserSel = NSSelectorFromString(@"mediaBrowserContainerModule");
            id browserModule = nil;
            if ([delegate respondsToSelector:browserSel]) {
                browserModule = ((id (*)(id, SEL))objc_msgSend)(delegate, browserSel);
            }

            // Get selected items appropriate for this effect
            NSArray *items = nil;
            if (browserModule) {
                SEL itemsSel = NSSelectorFromString(@"_newSelectedItemsForAddEffectOperationForEffectClass:");
                if ([browserModule respondsToSelector:itemsSel]) {
                    items = ((id (*)(id, SEL, id))objc_msgSend)(browserModule, itemsSel, effectClass);
                }
            }

            // If no items from browser, try getting selected clips from timeline
            if (!items || [(NSArray *)items count] == 0) {
                id timelineModule = SpliceKit_getActiveTimelineModule();
                if (timelineModule) {
                    SEL selItemsSel = NSSelectorFromString(@"selectedItems");
                    if ([timelineModule respondsToSelector:selItemsSel]) {
                        items = ((id (*)(id, SEL))objc_msgSend)(timelineModule, selItemsSel);
                    }
                }
            }

            if (!items || [(NSArray *)items count] == 0) {
                result = @{@"error": @"No clips selected. Select a clip first with timeline_action('selectClipAtPlayhead')"};
                return;
            }

            NSString *error = nil;
            if (SpliceKit_executeAddEffectCommand(resolvedID, items, &error)) {
                result = @{@"status": @"ok", @"effect": effect[@"name"], @"effectID": resolvedID};
            } else {
                result = @{@"error": error ?: [NSString stringWithFormat:@"Failed to apply effect '%@'", effect[@"name"]]};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result ?: @{@"error": @"Failed to apply effect"};
}

#pragma mark - Title/Generator Insert (via Pasteboard)
NSDictionary *SpliceKit_handleTitleInsert(NSDictionary *params) {
    NSString *effectID = params[@"effectID"];
    NSString *name = params[@"name"];

    if (!effectID && !name) {
        return @{@"error": @"effectID or name parameter required"};
    }

    __block NSDictionary *result = nil;
    __block NSString *resolvedID = effectID;

    SpliceKit_executeOnMainThread(^{
        @try {
            Class ffEffect = objc_getClass("FFEffect");
            if (!ffEffect) { result = @{@"error": @"FFEffect class not found"}; return; }

            // Resolve name -> effectID if needed
            if (!resolvedID && name) {
                id allIDs = ((id (*)(id, SEL))objc_msgSend)((id)ffEffect, @selector(userVisibleEffectIDs));
                SEL nameSel = @selector(displayNameForEffectID:);
                NSString *lowerName = [name lowercaseString];

                // Normalize: strip non-alphanumeric chars for fuzzy comparison
                NSString *(^normalize)(NSString *) = ^NSString *(NSString *s) {
                    NSMutableString *out = [NSMutableString stringWithCapacity:s.length];
                    NSString *lower = [s lowercaseString];
                    for (NSUInteger i = 0; i < lower.length; i++) {
                        unichar c = [lower characterAtIndex:i];
                        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))
                            [out appendFormat:@"%C", c];
                    }
                    return out;
                };
                NSString *normalizedName = normalize(name);

                // Exact match first
                for (NSString *eid in allIDs) {
                    id dn = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, nameSel, eid);
                    if ([dn isKindOfClass:[NSString class]] &&
                        [[(NSString *)dn lowercaseString] isEqualToString:lowerName]) {
                        resolvedID = eid;
                        break;
                    }
                }
                // Normalized match
                if (!resolvedID) {
                    for (NSString *eid in allIDs) {
                        id dn = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, nameSel, eid);
                        if ([dn isKindOfClass:[NSString class]] &&
                            [normalize((NSString *)dn) isEqualToString:normalizedName]) {
                            resolvedID = eid;
                            break;
                        }
                    }
                }
                // Partial match fallback
                if (!resolvedID) {
                    for (NSString *eid in allIDs) {
                        id dn = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, nameSel, eid);
                        if ([dn isKindOfClass:[NSString class]] &&
                            [[(NSString *)dn lowercaseString] containsString:lowerName]) {
                            resolvedID = eid;
                            break;
                        }
                    }
                }
                if (!resolvedID) {
                    result = @{@"error": [NSString stringWithFormat:@"No title/generator found matching '%@'", name]};
                    return;
                }
            }

            // Use FCP's own pasteboard mechanism to insert titles/generators.
            // This is how addBasicTitle: works internally:
            // 1. Write effectID to FFPasteboard
            // 2. Call anchorWithPasteboard: on the timeline module
            Class ffPasteboard = objc_getClass("FFPasteboard");
            if (!ffPasteboard) {
                result = @{@"error": @"FFPasteboard class not found"};
                return;
            }

            // initWithName: consumes the allocated pasteboard and returns at +1.
            id pb = ((SpliceKitInitSend1)objc_msgSend)([ffPasteboard alloc],
                NSSelectorFromString(@"initWithName:"),
                @"com.apple.nle.custompasteboard");

            id nsPb = ((id (*)(id, SEL))objc_msgSend)(pb, NSSelectorFromString(@"pasteboard"));
            ((void (*)(id, SEL))objc_msgSend)(nsPb, @selector(clearContents));

            NSArray *effectIDs = @[resolvedID];
            ((void (*)(id, SEL, id, id))objc_msgSend)(pb,
                NSSelectorFromString(@"writeEffectIDs:project:"),
                effectIDs, nil);

            // Get timeline module and insert via anchor
            id timelineModule = SpliceKit_getActiveTimelineModule();
            if (!timelineModule) {
                result = @{@"error": @"No active timeline module"};
                return;
            }

            // Check if a title is already selected (replace mode) or insert new (anchor mode)
            SEL anchorSel = NSSelectorFromString(@"anchorWithPasteboard:backtimed:trackType:");
            if ([timelineModule respondsToSelector:anchorSel]) {
                ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(
                    timelineModule, anchorSel,
                    @"com.apple.nle.custompasteboard", NO, @"all");
            } else {
                result = @{@"error": @"Timeline module does not support anchorWithPasteboard:"};
                return;
            }

            id appliedName = ((id (*)(id, SEL, id))objc_msgSend)(
                (id)ffEffect, @selector(displayNameForEffectID:), resolvedID);

            result = @{
                @"status": @"ok",
                @"title": [appliedName isKindOfClass:[NSString class]] ? appliedName : @"Unknown",
                @"effectID": resolvedID,
            };

        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result ?: @{@"error": @"Failed to insert title"};
}

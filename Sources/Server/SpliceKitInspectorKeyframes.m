//
//  SpliceKitInspectorKeyframes.m
//  Finds keyframe targets and clears effect parameter keyframes.
//

#import "SpliceKitInspectorInternal.h"

static id SpliceKit_getClipAudioEffectStack(id clip);

static void SpliceKit_addInspectableKeyframeTargets(id owner,
    NSMutableArray *targets,
    NSMutableSet<NSString *> *seenTargets,
    NSString *ownerLabel);
static NSArray *SpliceKit_childClipsForKeyframeTraversal(id clip);

static void SpliceKit_collectKeyframeTargetsForClipRecursive(id clip,
    NSMutableArray *targets,
    NSMutableSet<NSString *> *seenTargets,
    NSMutableSet<NSString *> *seenClips,
    NSString *clipLabel);

static id SpliceKit_getClipAudioEffectStack(id clip) {
    if (!clip) return nil;
    @try {
        SEL aeSel = NSSelectorFromString(@"audioEffectsForIdentifier:");
        if ([clip respondsToSelector:aeSel]) {
            return ((id (*)(id, SEL, unsigned long long))objc_msgSend)(clip, aeSel, 0ULL);
        }
    } @catch (NSException *e) {}
    return nil;
}

static void SpliceKit_addUniqueKeyframeTarget(id target,
                                              NSMutableArray *targets,
                                              NSMutableSet<NSString *> *seen,
                                              NSString *label) {
    if (!target) return;
    NSString *key = [NSString stringWithFormat:@"%p", (__bridge void *)target];
    if ([seen containsObject:key]) return;
    [seen addObject:key];
    NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithObject:target forKey:@"target"];
    if (label.length > 0) entry[@"label"] = label;
    [targets addObject:entry];
}

static void SpliceKit_addKeyframeTargetsFromOwner(id owner,
                                                  NSArray<NSString *> *selectors,
                                                  NSMutableArray *targets,
                                                  NSMutableSet<NSString *> *seen,
                                                  NSString *ownerLabel) {
    if (!owner) return;
    for (NSString *selName in selectors) {
        @try {
            SEL sel = NSSelectorFromString(selName);
            if (![owner respondsToSelector:sel]) continue;
            id value = ((id (*)(id, SEL))objc_msgSend)(owner, sel);
            if (!value) continue;
            NSString *label = ownerLabel.length > 0
                ? [NSString stringWithFormat:@"%@.%@", ownerLabel, selName]
                : selName;
            SpliceKit_addUniqueKeyframeTarget(value, targets, seen, label);
        } @catch (NSException *e) {}
    }
}

static void SpliceKit_addInspectableKeyframeTargets(id owner,
                                                    NSMutableArray *targets,
                                                    NSMutableSet<NSString *> *seenTargets,
                                                    NSString *ownerLabel) {
    if (!owner) return;

    @try {
        SEL idsSel = NSSelectorFromString(@"inspectorTabIdentifiers");
        SEL channelsSel = NSSelectorFromString(@"inspectableChannelsForIdentifier:");
        if (![owner respondsToSelector:idsSel] || ![owner respondsToSelector:channelsSel]) return;

        id identifiers = ((id (*)(id, SEL))objc_msgSend)(owner, idsSel);
        if (![identifiers isKindOfClass:[NSArray class]]) return;

        for (id identifier in (NSArray *)identifiers) {
            if (!identifier) continue;
            id inspectable = ((id (*)(id, SEL, id))objc_msgSend)(owner, channelsSel, identifier);
            if ([inspectable isKindOfClass:[NSArray class]]) {
                NSUInteger idx = 0;
                for (id channel in (NSArray *)inspectable) {
                    NSString *label = [NSString stringWithFormat:@"%@.inspectable[%@][%lu]",
                                       ownerLabel ?: @"clip",
                                       [identifier description],
                                       (unsigned long)idx++];
                    SpliceKit_addUniqueKeyframeTarget(channel, targets, seenTargets, label);
                }
            } else if (inspectable) {
                NSString *label = [NSString stringWithFormat:@"%@.inspectable[%@]",
                                   ownerLabel ?: @"clip",
                                   [identifier description]];
                SpliceKit_addUniqueKeyframeTarget(inspectable, targets, seenTargets, label);
            }
        }
    } @catch (NSException *e) {}
}

static NSArray *SpliceKit_childClipsForKeyframeTraversal(id clip) {
    if (!clip) return @[];

    for (NSString *selName in @[@"descendentCompositedObjects", @"containedItems", @"allContainedItems"]) {
        @try {
            SEL sel = NSSelectorFromString(selName);
            if (![clip respondsToSelector:sel]) continue;
            id value = ((id (*)(id, SEL))objc_msgSend)(clip, sel);
            if ([value isKindOfClass:[NSArray class]]) return value;
            if ([value isKindOfClass:[NSSet class]]) return [(NSSet *)value allObjects];
        } @catch (NSException *e) {}
    }
    return @[];
}

static void SpliceKit_collectKeyframeTargetsForClipRecursive(id clip,
                                                            NSMutableArray *targets,
                                                            NSMutableSet<NSString *> *seenTargets,
                                                            NSMutableSet<NSString *> *seenClips,
                                                            NSString *clipLabel) {
    if (!clip) return;

    NSString *clipKey = [NSString stringWithFormat:@"%p", (__bridge void *)clip];
    if ([seenClips containsObject:clipKey]) return;
    [seenClips addObject:clipKey];

    NSString *baseLabel = clipLabel.length > 0 ? clipLabel : @"clip";

    id videoTarget = SpliceKit_effectDragVideoEffectsTarget(clip);
    SpliceKit_addUniqueKeyframeTarget(
        videoTarget, targets, seenTargets, [baseLabel stringByAppendingString:@".videoEffects"]);

    id clipEffectStack = SpliceKit_getClipEffectStack(clip);
    SpliceKit_addUniqueKeyframeTarget(
        clipEffectStack, targets, seenTargets, [baseLabel stringByAppendingString:@".effectStack"]);

    id clipAudioEffectStack = SpliceKit_getClipAudioEffectStack(clip);
    SpliceKit_addUniqueKeyframeTarget(
        clipAudioEffectStack,
        targets,
        seenTargets,
        [baseLabel stringByAppendingString:@".audioEffectsForIdentifier"]);

    SpliceKit_addKeyframeTargetsFromOwner(
        clip,
        @[@"videoEffects", @"audioEffects", @"localAudioEffects", @"effectStack"],
        targets,
        seenTargets,
        baseLabel);
    SpliceKit_addInspectableKeyframeTargets(clip, targets, seenTargets, baseLabel);

    id toolObj = nil;
    @try {
        SEL toolSel = NSSelectorFromString(@"representedToolObject");
        if ([clip respondsToSelector:toolSel]) {
            toolObj = ((id (*)(id, SEL))objc_msgSend)(clip, toolSel);
        }
    } @catch (NSException *e) {}
    if (toolObj && toolObj != clip) {
        SpliceKit_addKeyframeTargetsFromOwner(
            toolObj,
            @[@"videoEffects", @"audioEffects", @"localAudioEffects", @"effectStack"],
            targets,
            seenTargets,
            [baseLabel stringByAppendingString:@".representedToolObject"]);
        SpliceKit_addInspectableKeyframeTargets(
            toolObj,
            targets,
            seenTargets,
            [baseLabel stringByAppendingString:@".representedToolObject"]);
    }

    NSArray *children = SpliceKit_childClipsForKeyframeTraversal(clip);
    for (NSUInteger idx = 0; idx < children.count; idx++) {
        id child = children[idx];
        NSString *childLabel = [NSString stringWithFormat:@"%@.containedItems[%lu]",
                                baseLabel,
                                (unsigned long)idx];
        SpliceKit_collectKeyframeTargetsForClipRecursive(
            child, targets, seenTargets, seenClips, childLabel);
    }
}

NSArray<id> *SpliceKit_keyframeTargetsForClip(id clip) {
    NSMutableArray *entries = [NSMutableArray array];
    NSMutableSet<NSString *> *seenTargets = [NSMutableSet set];
    NSMutableSet<NSString *> *seenClips = [NSMutableSet set];
    if (!clip) return @[];

    SpliceKit_collectKeyframeTargetsForClipRecursive(
        clip, entries, seenTargets, seenClips, @"clip");

    NSMutableArray *targets = [NSMutableArray arrayWithCapacity:entries.count];
    for (NSDictionary *entry in entries) {
        id target = entry[@"target"];
        if (!target) continue;
        [targets addObject:target];
    }
    return targets;
}

static BOOL SpliceKit_visitInspectorChannels(id obj, id wanted, NSMutableArray *keyframed,
                                             NSMutableSet<NSString *> *seen, NSInteger depth) {
    if (!obj || depth > 10) return NO;
    if (obj == wanted) return YES;

    NSString *nodeKey = SpliceKit_handlePointerKey(obj);
    if ([seen containsObject:nodeKey]) return NO;
    [seen addObject:nodeKey];

    if ([obj isKindOfClass:[NSArray class]] || [obj isKindOfClass:[NSSet class]]) {
        for (id child in obj) {
            if (SpliceKit_visitInspectorChannels(child, wanted, keyframed, seen, depth)) return YES;
        }
        return NO;
    }

    SEL countSel = @selector(keyframeCount);
    if (keyframed && [obj respondsToSelector:countSel] &&
        ((NSInteger (*)(id, SEL))objc_msgSend)(obj, countSel) > 0) {
        [keyframed addObject:obj];
    }

    NSArray<NSString *> *childSelectors = @[
        @"channels",
        @"children",
        @"visibleEffects",
        @"rootChannel",
        @"effectChannels",
        @"propertyChannels",
        @"objectChannels",
        @"stackPropertyChannels",
        @"audioPropertyChannels",
        @"intrinsicChannels",
        @"intrinsicCompositeEffect",
        @"xform3DEffect",
        @"cropEffect",
        @"audioLevelChannel",
        @"positionChannel3D",
        @"scaleChannel3D",
        @"rotationChannel3D",
        @"anchorChannel3D",
        @"opacityChannel",
        @"blendModeChannel",
        @"xChannel",
        @"yChannel",
        @"zChannel",
        @"leftChannel",
        @"rightChannel",
        @"topChannel",
        @"bottomChannel"
    ];
    for (NSString *selName in childSelectors) {
        @try {
            SEL sel = NSSelectorFromString(selName);
            if (![obj respondsToSelector:sel]) continue;
            id child = ((id (*)(id, SEL))objc_msgSend)(obj, sel);
            if (!child) continue;
            if (SpliceKit_visitInspectorChannels(child, wanted, keyframed, seen, depth + 1)) return YES;
        } @catch (NSException *e) {
            if (keyframed) @throw;
        }
    }
    return NO;
}

BOOL SpliceKit_inspectorContainsChannel(id root, id channel) {
    if (![channel respondsToSelector:@selector(setCurveDoubleValue:atTime:options:)]) return NO;
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id target in SpliceKit_keyframeTargetsForClip(root)) {
        if (SpliceKit_visitInspectorChannels(target, channel, nil, seen, 0)) return YES;
    }
    return NO;
}

NSDictionary *SpliceKit_removeAllKeyframesFromEffectStack(id effectStack, NSString *actionName) {
    __block NSUInteger channelsCleared = 0;
    __block NSUInteger keyframesRemoved = 0;
    NSString *error = SpliceKit_performTimelineEdit(actionName ?: @"Remove All Keyframes",
        ^NSString *(id timeline, id sequence, id root) {
            NSMutableArray *channels = [NSMutableArray array];
            SpliceKit_visitInspectorChannels(effectStack, nil, channels, [NSMutableSet set], 0);
            for (id channel in channels) {
                NSInteger count = ((NSInteger (*)(id, SEL))objc_msgSend)(channel, @selector(keyframeCount));
                if (count <= 0) continue;
                if (!SpliceKit_removeChannelKeyframes(channel)) return @"Failed to remove channel keyframes";
                channelsCleared++;
                keyframesRemoved += (NSUInteger)count;
            }
            return nil;
        });
    return error ? @{@"error": error} : @{
        @"channelsCleared": @(channelsCleared),
        @"keyframesRemoved": @(keyframesRemoved),
    };
}

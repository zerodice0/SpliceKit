//
//  SpliceKitParameters.m
//  Reads, sets, animates, resets and presses the parameters of any effect.
//

#import "SpliceKitParametersInternal.h"

#pragma mark - Targets

id SpliceKit_parameterRoot(id target) {
    if ([target isKindOfClass:objc_getClass("FFEffectStack")]) return SpliceKit_channelObject(target, @selector(rootChannel));
    return SpliceKit_channelObject(target, @selector(channelFolder));
}

id SpliceKit_parameterStack(id target) {
    if ([target isKindOfClass:objc_getClass("FFEffectStack")]) return target;
    return SpliceKit_channelObject(target, @selector(effectStack));
}

BOOL SpliceKit_loadEffect(id effect, NSTimeInterval timeout) {
    if (!SpliceKit_channelBool(effect, @selector(isLoadingInBackground))) return YES;
    SEL wait = @selector(waitForBackgroundLoadBeforeDate:disablePrioritizedWrites:);
    if (![effect respondsToSelector:wait]) return NO;
    ((BOOL (*)(id, SEL, id, BOOL))objc_msgSend)(effect, wait, [NSDate dateWithTimeIntervalSinceNow:timeout], NO);
    return !SpliceKit_channelBool(effect, @selector(isLoadingInBackground));
}

id SpliceKit_parameterTarget(NSDictionary *params, NSString **error) {
    NSString *handle = SpliceKit_jsonString(params[@"effect"]);
    id target = handle ? SpliceKit_resolveHandle(handle) : nil;
    if (![target isKindOfClass:objc_getClass("FFEffect")] && ![target isKindOfClass:objc_getClass("FFEffectStack")]) {
        *error = handle ? @"The effect handle is not valid. Call effects.inspect again."
                        : @"effect (a handle from effects.inspect) is required";
        return nil;
    }
    if ([target isKindOfClass:objc_getClass("FFEffect")] && !SpliceKit_loadEffect(target, 20)) {
        *error = @"The effect is still loading. Try again.";
        return nil;
    }
    if (!SpliceKit_parameterRoot(target)) {
        *error = @"This effect has no parameters";
        return nil;
    }
    return target;
}

id SpliceKit_parameterItem(id target) {
    return SpliceKit_channelObject(SpliceKit_parameterStack(target), @selector(anchoredObject));
}

id SpliceKit_parameterContainer(void) {
    id timeline = SpliceKit_getActiveTimelineModule();
    return SpliceKit_channelObject(timeline, @selector(rootItem)) ?:
        SpliceKit_channelObject(SpliceKit_channelObject(timeline, @selector(sequence)), @selector(primaryObject));
}

NSString *SpliceKit_editParameters(id target, NSString *name, NSString *(^edit)(void)) {
    id stack = SpliceKit_parameterStack(target);
    return stack ? SpliceKit_performLibraryEdit(stack, name, edit) : @"This effect is not on a clip";
}

// Final Cut Pro's inspector changes channels this way. It records undo, saves, and updates the viewer.
static NSString *SpliceKit_changeChannel(id target, id channel, NSString *(^change)(void)) {
    id changes = [[objc_getClass("FFChannelChangeController") alloc] init];
    if (!changes) return @"This version of Final Cut Pro cannot save parameter changes";
    id item = SpliceKit_parameterItem(target);
    NSString *name = @"Change Parameters", *failure = nil;
    ((void (*)(id, SEL, id, id))objc_msgSend)(changes, @selector(beginChannelChanges:forObject:), name, item);
    @try {
        ((void (*)(id, SEL, id))objc_msgSend)(changes, @selector(willSetChannel:), channel);
        @try {
            failure = change();
        } @finally {
            ((void (*)(id, SEL, id))objc_msgSend)(changes, @selector(didSetChannel:), channel);
        }
        if (failure) ((void (*)(id, SEL, BOOL))objc_msgSend)(changes, @selector(setRollbackToInitialState:), YES);
    } @finally {
        ((void (*)(id, SEL, id, id))objc_msgSend)(changes, @selector(endChannelChanges:forObject:), name, item);
    }
    return failure;
}

// Converts an optional "time" in timeline seconds. Without one the constant value is used.
static BOOL SpliceKit_parameterTime(NSDictionary *params, id target, CMTime *time, NSString **error) {
    *time = kCMTimeIndefinite;
    if (!params[@"time"]) return YES;
    NSNumber *seconds = SpliceKit_jsonNumber(params[@"time"]);
    if (!seconds) { *error = @"time must be a number of seconds on the timeline"; return NO; }
    *time = SpliceKit_channelTime(SpliceKit_parameterItem(target), SpliceKit_parameterContainer(), seconds.doubleValue);
    if (!CMTIME_IS_NUMERIC(*time)) { *error = @"The effect is not on the open timeline"; return NO; }
    return YES;
}

static id SpliceKit_parameterChannel(NSDictionary *params, id target, NSString **path, NSString **error) {
    NSString *address = SpliceKit_jsonString(params[@"parameter"]);
    if (!address.length) { *error = @"parameter (a path or label from params.get) is required"; return nil; }
    // Names of published parameters often repeat inside the template, so look at those first.
    id match = nil;
    NSUInteger count = 0;
    for (id channel in SpliceKit_channelArray(target, @selector(publishedChannels))) {
        NSString *name = SpliceKit_channelObject(channel, @selector(name)) ?: @"";
        if ([name caseInsensitiveCompare:address] != NSOrderedSame) continue;
        match = channel;
        count++;
    }
    id root = SpliceKit_parameterRoot(target);
    if (count == 1) {
        *path = SpliceKit_channelPath(match, root);
        return match;
    }
    return SpliceKit_findChannel(root, address, path, error);
}

static const unsigned int SpliceKitTextID = 369;
static const unsigned int SpliceKitFontSizeID = 3;

// The text, font and size of every text layer. A style folder holds the font and its size.
static NSArray *SpliceKit_describeText(id root, CMTime time) {
    Class textClass = objc_getClass("CHChannelText"), fontClass = objc_getClass("CHChannelTextFont");
    NSMutableArray *rows = [NSMutableArray array];
    SpliceKit_walkChannels(root, ^(id channel, NSArray *chain) {
        unsigned int channelID = SpliceKit_channelID(channel);
        BOOL shown = [channel isKindOfClass:fontClass] ||
            // Other text channels hold internal values, such as identifiers.
            (channelID == SpliceKitTextID && [channel isKindOfClass:textClass]);
        if (!shown && channelID == SpliceKitFontSizeID && chain.count > 1) {
            shown = [[SpliceKit_channelChildren(chain[chain.count - 2]) valueForKey:@"class"] containsObject:fontClass];
        }
        if (shown) [rows addObject:SpliceKit_describeChannel(channel, SpliceKit_chainPath(chain), SpliceKit_chainLabel(chain), time)];
    });
    return rows;
}

// Rows for the controls in the inspector. Other channels are marked hidden: the inside of a
// Motion template, or values that Final Cut Pro shows in its own editors, such as Color Board.
NSArray *SpliceKit_describeParameters(id target, BOOL includeHidden, CMTime time) {
    id root = SpliceKit_parameterRoot(target);
    NSMutableArray *rows = [NSMutableArray array];
    BOOL isPublished = SpliceKit_channelBool(target, @selector(hasPublishedChannels));
    if (includeHidden || !isPublished) {
        BOOL isEffect = [target isKindOfClass:objc_getClass("FFEffect")];
        SpliceKit_describeChannels(root, @"", @"", includeHidden || (isEffect && !isPublished), time, rows);
        if (includeHidden) return rows;
        // Leave out the channels of effects that effects.inspect lists on their own.
        NSMutableArray *nested = [SpliceKit_channelArray(target, @selector(innerEffects)) mutableCopy];
        [nested addObjectsFromArray:SpliceKit_channelArray(target, @selector(effects))];
        id own = isEffect ? nil : SpliceKit_channelObject(SpliceKit_parameterItem(target), @selector(effect));
        if (own) [nested addObject:own];
        for (id effect in nested) {
            NSString *prefix = [SpliceKit_channelPath(SpliceKit_parameterRoot(effect), root) stringByAppendingString:@"/"];
            [rows filterUsingPredicate:[NSPredicate predicateWithFormat:@"NOT path BEGINSWITH %@", prefix]];
        }
        return rows;
    }
    for (id channel in SpliceKit_channelArray(target, @selector(filteredPublishedChannels))) {
        NSString *path = SpliceKit_channelPath(channel, root);
        NSString *name = SpliceKit_channelObject(channel, @selector(name)) ?: @"";
        if ([SpliceKit_channelKind(channel) isEqualToString:@"group"]) {
            SpliceKit_describeChannels(channel, path, name, NO, time, rows);
        } else {
            [rows addObject:SpliceKit_describeChannel(channel, path, name, time)];
        }
    }
    if (!rows.count && ![target isKindOfClass:objc_getClass("FFMotionEffect")]) {
        // Color corrections publish nothing, because Final Cut Pro shows them in its own editors.
        SpliceKit_describeChannels(root, @"", @"", YES, time, rows);
        return rows;
    }
    // The Text inspector edits these without the template publishing them.
    NSSet *listed = [NSSet setWithArray:[rows valueForKey:@"path"]];
    for (NSDictionary *row in SpliceKit_describeText(root, time)) if (![listed containsObject:row[@"path"]]) [rows addObject:row];
    return rows;
}

// Compound parameters also hold options, such as Speed, that never animate.
static NSArray *SpliceKit_animatedCurves(id channel) {
    NSMutableArray *curves = [NSMutableArray array];
    for (id curve in SpliceKit_channelCurves(channel)) {
        if (SpliceKit_channelBool(curve, @selector(allowsKeyframes))) [curves addObject:curve];
    }
    return curves;
}

static NSUInteger SpliceKit_curveKeyframes(id channel) {
    NSUInteger count = 0;
    for (id curve in SpliceKit_channelCurves(channel)) {
        if ([curve respondsToSelector:@selector(keyframeCount)]) {
            count += ((NSUInteger (*)(id, SEL))objc_msgSend)(curve, @selector(keyframeCount));
        }
    }
    return count;
}

#pragma mark - params.get

NSDictionary *SpliceKit_handleParamsGet(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil, *path = @"";
            id target = SpliceKit_parameterTarget(params, &error);
            CMTime time = kCMTimeIndefinite;
            if (!target || !SpliceKit_parameterTime(params, target, &time, &error)) { result = @{@"error": error}; return; }
            id item = SpliceKit_parameterItem(target), container = SpliceKit_parameterContainer();
            NSMutableArray *rows = [NSMutableArray array];
            BOOL hidden = [params[@"hidden"] boolValue];
            if (params[@"parameter"]) {
                id channel = SpliceKit_parameterChannel(params, target, &path, &error);
                if (!channel) { result = @{@"error": error}; return; }
                NSString *name = SpliceKit_channelObject(channel, @selector(name)) ?: @"";
                if ([SpliceKit_channelKind(channel) isEqualToString:@"group"]) {
                    SpliceKit_describeChannels(channel, path, name, hidden, time, rows);
                } else {
                    NSMutableDictionary *row = SpliceKit_describeChannel(channel, path, name, time);
                    NSArray *keyframes = SpliceKit_channelKeyframes(channel, item, container);
                    if (keyframes.count) row[@"keyframeList"] = keyframes;
                    [rows addObject:row];
                }
            } else {
                [rows addObjectsFromArray:SpliceKit_describeParameters(target, hidden, time)];
            }
            result = @{@"parameters": rows, @"count": @(rows.count)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}

#pragma mark - params.set

// A title keeps drawing its old text until this runs. Callers run it before and after a change,
// so that it also follows the change when Final Cut Pro replays the steps for undo or redo.
static void SpliceKit_layOutText(id target) {
    SEL layOut = @selector(_rebuildAllTextFromCurrentStringChannelState);
    if (![target respondsToSelector:layOut]) return;
    ((void (*)(id, SEL))objc_msgSend)(target, layOut);
    id handler = SpliceKit_channelObject(SpliceKit_parameterItem(target), @selector(undoHandler));
    NSUndoManager *undo = SpliceKit_channelObject(handler, @selector(undoManager));
    [undo registerUndoWithTarget:target handler:^(id effect) { SpliceKit_layOutText(effect); }];
}

static NSString *SpliceKit_setParameter(id target, NSDictionary *entry, NSString **path) {
    NSString *error = nil;
    if (![entry isKindOfClass:[NSDictionary class]] || !entry[@"value"]) return @"Each entry needs parameter and value";
    id channel = SpliceKit_parameterChannel(entry, target, path, &error);
    CMTime time = kCMTimeIndefinite;
    if (!channel || !SpliceKit_parameterTime(entry, target, &time, &error)) return error;
    if (!CMTIME_IS_NUMERIC(time) && SpliceKit_curveKeyframes(channel)) {
        return @"This parameter is animated. Provide time, or remove its keyframes first.";
    }
    BOOL isText = [SpliceKit_channelKind(channel) isEqualToString:@"text"];
    if (isText) SpliceKit_layOutText(target);
    NSString *failure = SpliceKit_changeChannel(target, channel, ^NSString *{
        NSArray *curves = CMTIME_IS_NUMERIC(time) ? SpliceKit_animatedCurves(channel) : nil;
        if (curves && !curves.count) return @"This parameter cannot be animated. Omit time.";
        for (id curve in curves) {
            if (!((BOOL (*)(id, SEL, CMTime))objc_msgSend)(curve, @selector(hasKeyframeAtTime:), time)) {
                ((void (*)(id, SEL, CMTime))objc_msgSend)(curve, @selector(addKeyframeAtTime:), time);
            }
        }
        return SpliceKit_writeChannel(channel, entry[@"value"], time);
    });
    if (isText) SpliceKit_layOutText(target);
    return failure;
}

NSDictionary *SpliceKit_handleParamsSet(NSDictionary *params) {
    NSArray *entries = params[@"values"] ?: @[params];
    if (![entries isKindOfClass:[NSArray class]] || !entries.count) return @{@"error": @"values must be a non-empty array"};
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        __block NSString *error = nil;
        id target = SpliceKit_parameterTarget(params, &error);
        if (!target) { result = @{@"error": error}; return; }
        NSMutableArray *paths = [NSMutableArray array];
        error = SpliceKit_editParameters(target, @"Change Parameters", ^NSString *{
            for (NSDictionary *entry in entries) {
                NSString *path = nil;
                NSString *failure = SpliceKit_setParameter(target, entry, &path);
                if (failure) {
                    id name = [entry isKindOfClass:[NSDictionary class]] ? entry[@"parameter"] : nil;
                    return name ? [NSString stringWithFormat:@"%@: %@", name, failure] : failure;
                }
                [paths addObject:path];
            }
            return nil;
        });
        if (error) { result = @{@"error": error}; return; }
        NSMutableArray *rows = [NSMutableArray array];
        for (NSUInteger i = 0; i < paths.count; i++) {
            NSString *path = nil, *failure = nil;
            id channel = SpliceKit_findChannel(SpliceKit_parameterRoot(target), paths[i], &path, &failure);
            CMTime time = kCMTimeIndefinite;
            SpliceKit_parameterTime(entries[i], target, &time, &failure);
            id value = channel ? SpliceKit_parameterValue(channel, SpliceKit_channelKind(channel), time) : nil;
            [rows addObject:@{@"path": paths[i], @"label": SpliceKit_channelObject(channel, @selector(name)) ?: @"",
                              @"value": value ?: NSNull.null}];
        }
        result = @{@"status": @"ok", @"parameters": rows};
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}

#pragma mark - params.keyframes

static NSString *SpliceKit_changeKeyframes(NSDictionary *params, NSString *action, id target, id channel) {
    NSString *error = nil;
    CMTime time = kCMTimeIndefinite, destination = kCMTimeIndefinite;
    if ([action isEqualToString:@"clear"]) {
        for (id curve in SpliceKit_channelCurves(channel)) {
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(curve, @selector(removeAllKeyframes:), 0);
        }
        return nil;
    }
    if (!params[@"time"]) return @"time is required";
    if (!SpliceKit_parameterTime(params, target, &time, &error)) return error;
    if ([action isEqualToString:@"move"]) {
        if (!params[@"to"]) return @"to is required";
        if (!SpliceKit_parameterTime(@{@"time": params[@"to"]}, target, &destination, &error)) return error;
    }
    NSString *curveName = SpliceKit_jsonString(params[@"interpolation"]).lowercaseString;
    NSNumber *interpolation = SpliceKit_jsonNumber(params[@"interpolation"])
        ?: curveName ? @{@"constant": @0, @"linear": @1, @"smooth": @4}[curveName] : nil;
    if ([action isEqualToString:@"interpolate"] && !interpolation) {
        return @"interpolation must be constant, linear, smooth, or a number";
    }
    NSUInteger changed = 0;
    NSArray *curves = SpliceKit_animatedCurves(channel);
    if (!curves.count) return @"This parameter cannot be animated";
    for (id curve in curves) {
        if ([action isEqualToString:@"add"]) {
            ((void (*)(id, SEL, CMTime))objc_msgSend)(curve, @selector(addKeyframeAtTime:), time);
            changed++;
            continue;
        }
        if (!((BOOL (*)(id, SEL, CMTime))objc_msgSend)(curve, @selector(hasKeyframeAtTime:), time)) continue;
        if ([action isEqualToString:@"remove"]) {
            changed += ((BOOL (*)(id, SEL, CMTime))objc_msgSend)(curve, @selector(removeKeyframeAtTime:), time);
        } else if ([action isEqualToString:@"move"]) {
            changed += ((BOOL (*)(id, SEL, CMTime, CMTime))objc_msgSend)(
                curve, @selector(moveKeyframeAtTime:toTime:), time, destination);
        } else {
            void *key = ((void *(*)(id, SEL, CMTime))objc_msgSend)(curve, @selector(keyframeAtTime:), time);
            if (!key) continue;
            ((void (*)(id, SEL, void *, unsigned int))objc_msgSend)(
                curve, @selector(setSegmentInterpolation:interpolation:), key, interpolation.unsignedIntValue);
            changed++;
        }
    }
    return changed ? nil : @"There is no keyframe at that time";
}

NSDictionary *SpliceKit_handleParamsKeyframes(NSDictionary *params) {
    NSString *action = SpliceKit_jsonString(params[@"action"] ?: @"list");
    if (![@[@"list", @"add", @"remove", @"move", @"clear", @"interpolate"] containsObject:action ?: @""]) {
        return @{@"error": @"action must be list, add, remove, move, clear, or interpolate"};
    }
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil, *path = nil;
            id target = SpliceKit_parameterTarget(params, &error);
            id channel = target ? SpliceKit_parameterChannel(params, target, &path, &error) : nil;
            if (channel && ![action isEqualToString:@"list"]) {
                error = SpliceKit_editParameters(target, @"Change Keyframes", ^NSString *{
                    return SpliceKit_changeChannel(target, channel, ^NSString *{
                        return SpliceKit_changeKeyframes(params, action, target, channel);
                    });
                });
            }
            result = error ? @{@"error": error}
                : @{@"status": @"ok", @"path": path, @"keyframes": SpliceKit_channelKeyframes(
                    channel, SpliceKit_parameterItem(target), SpliceKit_parameterContainer())};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}

#pragma mark - params.reset and params.press

NSDictionary *SpliceKit_handleParamsReset(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        NSString *error = nil, *path = @"";
        id target = SpliceKit_parameterTarget(params, &error);
        id channel = !target ? nil : params[@"parameter"]
            ? SpliceKit_parameterChannel(params, target, &path, &error) : SpliceKit_parameterRoot(target);
        if (channel) {
            error = SpliceKit_editParameters(target, @"Reset Parameters", ^NSString *{
                NSArray *channels = [SpliceKit_channelKind(channel) isEqualToString:@"group"]
                    ? SpliceKit_channelCurves(channel) : @[channel];
                for (id each in channels) {
                    NSString *failure = SpliceKit_changeChannel(target, each, ^NSString *{
                        ((void (*)(id, SEL))objc_msgSend)(each, @selector(reset));
                        return nil;
                    });
                    if (failure) return failure;
                }
                return nil;
            });
        }
        result = error ? @{@"error": error} : @{@"status": @"ok", @"path": path};
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}

NSDictionary *SpliceKit_handleParamsPress(NSDictionary *params) {
    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil, *path = nil;
            id target = SpliceKit_parameterTarget(params, &error);
            id channel = target ? SpliceKit_parameterChannel(params, target, &path, &error) : nil;
            if (channel && ![SpliceKit_channelKind(channel) isEqualToString:@"button"]) error = @"This parameter is not a button";
            if (!error) ((void (*)(id, SEL))objc_msgSend)(channel, @selector(performCallback));
            result = error ? @{@"error": error} : @{@"status": @"ok", @"path": path};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Final Cut Pro is busy"};
}

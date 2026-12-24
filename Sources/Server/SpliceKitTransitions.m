//
//  SpliceKitTransitions.m
//  Lists and applies Final Cut Pro transitions.
//

#import "SpliceKitFreezeExtendInternal.h"
#import "SpliceKitTimelineEdit.h"

#pragma mark - Transition Handlers
//
// List and apply FCP's 376+ built-in transitions. The freeze_extend option
// adds freeze frames beyond clip edges when there's not enough media overlap.
//
NSDictionary *SpliceKit_handleTransitionsList(NSDictionary *params) {
    NSString *filter = params[@"filter"];
    if (filter && ![filter isKindOfClass:[NSString class]]) return @{@"error": @"filter must be a string"};
    NSString *lowerFilter = filter.lowercaseString;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            Class ffEffect = objc_getClass("FFEffect");
            if (!ffEffect) { result = @{@"error": @"FFEffect class not found"}; return; }

            // Get all user-visible effect IDs
            id allIDs = ((id (*)(id, SEL))objc_msgSend)((id)ffEffect, @selector(userVisibleEffectIDs));
            if (!allIDs) { result = @{@"error": @"No effect IDs returned"}; return; }

            SEL typeSel = @selector(effectTypeForEffectID:);
            SEL nameSel = @selector(displayNameForEffectID:);
            SEL catSel = @selector(categoryForEffectID:);

            NSMutableArray *transitions = [NSMutableArray array];
            NSString *transitionType = @"effect.video.transition";

            for (NSString *effectID in allIDs) {
                @autoreleasepool {
                    id type = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, typeSel, effectID);
                    if (![type isKindOfClass:[NSString class]]) continue;
                    if (![(NSString *)type isEqualToString:transitionType]) continue;

                    id name = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, nameSel, effectID);
                    id category = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, catSel, effectID);

                    NSString *displayName = [name isKindOfClass:[NSString class]] ? (NSString *)name : @"Unknown";
                    NSString *catName = [category isKindOfClass:[NSString class]] ? (NSString *)category : @"";

                    if (lowerFilter.length > 0 && ![displayName.lowercaseString containsString:lowerFilter] &&
                        ![catName.lowercaseString containsString:lowerFilter]) continue;

                    [transitions addObject:@{
                        @"name": displayName,
                        @"effectID": effectID,
                        @"category": catName,
                    }];
                }
            }

            // Get the current default
            id defaultID = ((id (*)(id, SEL))objc_msgSend)((id)ffEffect,
                @selector(defaultVideoTransitionEffectID));
            NSString *defaultName = @"";
            if (defaultID) {
                id dn = ((id (*)(id, SEL, id))objc_msgSend)((id)ffEffect, nameSel, defaultID);
                if ([dn isKindOfClass:[NSString class]]) defaultName = dn;
            }

            result = @{
                @"transitions": transitions,
                @"count": @(transitions.count),
                @"defaultTransition": @{
                    @"name": defaultName,
                    @"effectID": defaultID ?: @"",
                },
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    [result[@"transitions"] sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] compare:b[@"name"]];
    }];
    return result ?: @{@"error": @"Failed to list transitions"};
}

static BOOL SpliceKit_waitForTransitionInsertion(id timeline, NSUInteger previousCount, NSTimeInterval timeout) {
    SpliceKit_spinUntil(timeout, ^BOOL{ return SpliceKit_transitionCount(timeline) > previousCount; });
    return SpliceKit_transitionCount(timeline) > previousCount;
}

NSDictionary *SpliceKit_handleTransitionsApply(NSDictionary *params) {
    NSString *effectID = SpliceKit_jsonString(params[@"effectID"]);
    NSString *name = SpliceKit_jsonString(params[@"name"]);
    NSNumber *freeze = SpliceKit_jsonNumber(params[@"freezeExtend"] ?: @YES);
    if ((params[@"effectID"] && !effectID) || (params[@"name"] && !name) ||
        !freeze || (freeze.doubleValue != 0 && freeze.doubleValue != 1)) {
        return @{@"error": @"effectID and name must be strings; freezeExtend must be a boolean"};
    }
    BOOL freezeExtend = freeze.boolValue;

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        static BOOL applying;
        if (applying) { result = @{@"error": @"A transition is already being applied"}; return; }
        applying = YES;
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (!sequence) { result = @{@"error": @"No active timeline module"}; return; }
            NSString *busy = SpliceKit_openEditError(sequence);
            if (busy) { result = @{@"error": busy}; return; }
            NSDictionary *effect = SpliceKit_resolveEffectDescriptor(effectID, name, SpliceKitEffectScopeTransition);
            if (effect[@"error"]) { result = effect; return; }
            NSString *resolvedID = effect[@"effectID"];
            NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
            NSString *key = @"FFDefaultVideoTransition";
            id saved = [defaults objectForKey:key];
            NSUInteger before = SpliceKit_transitionCount(timeline);
            @try {
                [defaults setObject:resolvedID forKey:key];
                if (freezeExtend) SpliceKit_beginFreezeExtend(sequence);
                SEL add = @selector(addTransition:);
                if ([timeline respondsToSelector:add]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(timeline, add, nil);
                } else {
                    [NSApp sendAction:add to:nil from:nil];
                }
                if (freezeExtend && sFreezeExtendFailure) {
                    result = @{@"error": sFreezeExtendFailure};
                    return;
                }
                if (!SpliceKit_waitForTransitionInsertion(timeline, before, 0.5)) {
                    result = @{@"error": @"No transition was inserted at the current edit point"};
                    return;
                }
                result = @{@"status": @"ok", @"transition": effect[@"name"], @"effectID": resolvedID,
                           @"freezeExtended": freezeExtend && sFreezeExtendDidApply ? @YES : @NO};
            } @finally {
                SpliceKit_endFreezeExtend();
                if (saved) [defaults setObject:saved forKey:key];
                else [defaults removeObjectForKey:key];
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason ?: e.name]};
        } @finally {
            applying = NO;
        }
    });
    return result ?: @{@"error": @"Failed to apply transition"};
}

//
//  SpliceKitEffectBrowserUIAdjustmentClip.m
//  Resolves dragged effects and identifies the adjustment clips created by a drop.
//

#import "SpliceKitEffectBrowserUIInternal.h"

Class SpliceKit_findLoadedClassNamed(const char *wantedName) {
    if (!wantedName) return Nil;

    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes) return Nil;

    Class foundClass = Nil;
    for (unsigned int i = 0; i < classCount; i++) {
        const char *className = class_getName(classes[i]);
        if (className && strcmp(className, wantedName) == 0) {
            foundClass = classes[i];
            break;
        }
    }

    free(classes);
    return foundClass;
}

static NSArray *SpliceKit_effectDragSelectedItems(id timelineModule) {
    if (!timelineModule) return nil;

    SEL selSel = NSSelectorFromString(@"selectedItems:includeItemBeforePlayheadIfLast:");
    if (![timelineModule respondsToSelector:selSel]) return nil;

    id selected = ((id (*)(id, SEL, BOOL, BOOL))objc_msgSend)(timelineModule, selSel, NO, NO);
    return [selected isKindOfClass:[NSArray class]] ? [(NSArray *)selected copy] : nil;
}

static NSArray *SpliceKit_effectDragContainedItems(id timelineModule) {
    if (!timelineModule) return nil;

    SEL seqSel = NSSelectorFromString(@"sequence");
    id sequence = [timelineModule respondsToSelector:seqSel]
        ? ((id (*)(id, SEL))objc_msgSend)(timelineModule, seqSel)
        : nil;
    if (!sequence) return nil;

    id itemsSource = nil;
    if ([sequence respondsToSelector:@selector(primaryObject)]) {
        id primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
        if (primaryObj && [primaryObj respondsToSelector:@selector(containedItems)]) {
            itemsSource = ((id (*)(id, SEL))objc_msgSend)(primaryObj, @selector(containedItems));
        }
    }
    if (!itemsSource && [sequence respondsToSelector:@selector(containedItems)]) {
        itemsSource = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(containedItems));
    }

    return [itemsSource isKindOfClass:[NSArray class]] ? [(NSArray *)itemsSource copy] : nil;
}

static NSSet *SpliceKit_effectDragPointerSet(NSArray *objects) {
    NSMutableSet *result = [NSMutableSet setWithCapacity:objects.count];
    for (id object in objects) {
        if (object) {
            [result addObject:[NSValue valueWithNonretainedObject:object]];
        }
    }
    return result;
}

static BOOL SpliceKit_effectDragLooksLikeAdjustmentClip(id clip) {
    if (!clip) return NO;

    NSString *className = NSStringFromClass([clip class]) ?: @"";
    if ([className localizedCaseInsensitiveContainsString:@"adjust"]) {
        return YES;
    }

    if ([clip respondsToSelector:@selector(displayName)]) {
        id name = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName));
        if ([name isKindOfClass:[NSString class]] &&
            [(NSString *)name localizedCaseInsensitiveContainsString:@"adjustment"]) {
            return YES;
        }
    }

    return NO;
}

void SpliceKit_effectDragExtractEffectInfo(
    id pasteboard, id timelineModule, NSString **outEffectID, NSString **outEffectName)
{
    NSString *effectID = nil;
    NSString *effectName = nil;

    if (pasteboard && timelineModule) {
        SEL seqSel = NSSelectorFromString(@"sequence");
        id sequence = [timelineModule respondsToSelector:seqSel]
            ? ((id (*)(id, SEL))objc_msgSend)(timelineModule, seqSel)
            : nil;
        SEL newMediaSel = NSSelectorFromString(@"newMediaWithSequence:fromURL:options:");
        if (sequence && [pasteboard respondsToSelector:newMediaSel]) {
            id items = ((id (*)(id, SEL, id, id, id))objc_msgSend)(
                pasteboard, newMediaSel, sequence, nil, nil);
            for (id item in items) {
                id object = item;
                SEL objectSel = NSSelectorFromString(@"object");
                if ([item respondsToSelector:objectSel]) {
                    id inner = ((id (*)(id, SEL))objc_msgSend)(item, objectSel);
                    if (inner) object = inner;
                }
                if ([object respondsToSelector:@selector(effectID)]) {
                    id resolvedEffectID = ((id (*)(id, SEL))objc_msgSend)(object, @selector(effectID));
                    if ([resolvedEffectID isKindOfClass:[NSString class]] &&
                        [(NSString *)resolvedEffectID length] > 0) {
                        effectID = resolvedEffectID;
                        break;
                    }
                }
            }
        }
    }

    if (effectID) {
        Class ffEffect = objc_getClass("FFEffect");
        if (ffEffect && [ffEffect respondsToSelector:@selector(displayNameForEffectID:)]) {
            id displayName = ((id (*)(id, SEL, id))objc_msgSend)(
                (id)ffEffect, @selector(displayNameForEffectID:), effectID);
            if ([displayName isKindOfClass:[NSString class]] && [(NSString *)displayName length] > 0) {
                effectName = displayName;
            }
        }
    }

    if (outEffectID) *outEffectID = effectID;
    if (outEffectName) *outEffectName = effectName;
}

id SpliceKit_effectDragVideoEffectsTarget(id clip) {
    if (!clip) return nil;

    SEL veSel = NSSelectorFromString(@"videoEffects");
    if ([clip respondsToSelector:veSel]) {
        id videoEffects = ((id (*)(id, SEL))objc_msgSend)(clip, veSel);
        if (videoEffects) return videoEffects;
    }

    SEL toolSel = NSSelectorFromString(@"representedToolObject");
    if ([clip respondsToSelector:toolSel]) {
        id toolObj = ((id (*)(id, SEL))objc_msgSend)(clip, toolSel);
        if (toolObj && [toolObj respondsToSelector:veSel]) {
            return ((id (*)(id, SEL))objc_msgSend)(toolObj, veSel);
        }
    }

    return nil;
}

static BOOL SpliceKit_effectDragClipHasEffectID(id clip, NSString *effectID) {
    if (!clip || effectID.length == 0) return NO;

    SEL effectsSel = NSSelectorFromString(@"effects");
    if (![clip respondsToSelector:effectsSel]) return NO;

    id effects = ((id (*)(id, SEL))objc_msgSend)(clip, effectsSel);
    if (![effects isKindOfClass:[NSArray class]]) return NO;

    for (id effect in (NSArray *)effects) {
        if ([effect respondsToSelector:@selector(effectID)]) {
            id existingID = ((id (*)(id, SEL))objc_msgSend)(effect, @selector(effectID));
            if ([existingID isKindOfClass:[NSString class]] &&
                [(NSString *)existingID isEqualToString:effectID]) {
                return YES;
            }
        }
    }

    return NO;
}

static id SpliceKit_effectDragFindCreatedClip(
    id timelineModule, NSArray *itemsBefore, NSArray *selectedBefore)
{
    NSSet *selectedBeforePointers = SpliceKit_effectDragPointerSet(selectedBefore ?: @[]);
    NSArray *selectedAfter = SpliceKit_effectDragSelectedItems(timelineModule) ?: @[];

    id firstNewSelected = nil;
    for (id item in selectedAfter) {
        if (![selectedBeforePointers containsObject:[NSValue valueWithNonretainedObject:item]]) {
            if (SpliceKit_effectDragLooksLikeAdjustmentClip(item)) {
                return item;
            }
            if (!firstNewSelected) firstNewSelected = item;
        }
    }

    NSSet *beforePointers = SpliceKit_effectDragPointerSet(itemsBefore ?: @[]);
    NSArray *itemsAfter = SpliceKit_effectDragContainedItems(timelineModule) ?: @[];
    id firstNewItem = nil;
    for (id item in itemsAfter) {
        if (![beforePointers containsObject:[NSValue valueWithNonretainedObject:item]]) {
            if (SpliceKit_effectDragLooksLikeAdjustmentClip(item)) {
                return item;
            }
            if (!firstNewItem) firstNewItem = item;
        }
    }

    if (firstNewSelected) return firstNewSelected;
    if (firstNewItem) return firstNewItem;

    if ([selectedAfter respondsToSelector:@selector(firstObject)]) {
        return [selectedAfter firstObject];
    }
    return nil;
}

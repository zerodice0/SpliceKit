//
//  SpliceKitMixerBusEffectsInstances.m
//  Tracks individual managed bus effect instances without retaining the timeline.
//

#import "SpliceKitMixerBusEffectsInternal.h"

@interface SpliceKitMixerBusInstance : NSObject
@property(nonatomic, weak) id object;
@property(nonatomic, weak) id effect;
@end

@implementation SpliceKitMixerBusInstance
@end

static BOOL SpliceKit_mixerEffectMatchesManagedEntry(id effect, NSDictionary *entry) {
    id effectID = [effect respondsToSelector:@selector(effectID)]
        ? ((id (*)(id, SEL))objc_msgSend)(effect, @selector(effectID)) : nil;
    if ([entry[@"effectID"] length] > 0 && effectID) {
        return [entry[@"effectID"] isEqual:[effectID description]];
    }
    id name = [effect respondsToSelector:@selector(displayName)]
        ? ((id (*)(id, SEL))objc_msgSend)(effect, @selector(displayName)) : nil;
    return name && [entry[@"name"] isEqual:[name description]];
}

void SpliceKit_mixerForgetManagedInstance(NSMutableDictionary *entry, id object) {
    NSMutableArray<SpliceKitMixerBusInstance *> *instances = entry[@"instances"];
    for (NSUInteger index = instances.count; index > 0; index--) {
        id owner = instances[index - 1].object;
        if (!owner || owner == object) [instances removeObjectAtIndex:index - 1];
    }
}

BOOL SpliceKit_mixerCaptureManagedInstanceAfterApply(NSMutableDictionary *entry, id object, NSArray *priorEffects) {
    id stack = SpliceKit_mixerBusEffectStackForObject(object);
    for (id effect in SpliceKit_mixerEffectsInStack(stack)) {
        if ([priorEffects indexOfObjectIdenticalTo:effect] != NSNotFound ||
            !SpliceKit_mixerEffectMatchesManagedEntry(effect, entry)) continue;
        SpliceKit_mixerForgetManagedInstance(entry, object);
        SpliceKitMixerBusInstance *instance = [SpliceKitMixerBusInstance new];
        instance.object = object;
        instance.effect = effect;
        [entry[@"instances"] addObject:instance];
        return YES;
    }
    return NO;
}

NSArray *SpliceKit_mixerTrackedBusObjects(NSDictionary *entry) {
    NSArray<SpliceKitMixerBusInstance *> *instances = entry[@"instances"];
    NSMutableArray *objects = [NSMutableArray arrayWithCapacity:instances.count];
    for (SpliceKitMixerBusInstance *instance in instances) {
        id object = instance.object;
        if (object) [objects addObject:object];
    }
    return objects;
}

static id SpliceKit_mixerResolveBusInstance(SpliceKitMixerBusInstance *instance, id object,
                                           id *outStack, NSInteger *outIndex) {
    id effect = instance.effect;
    if (!object || !effect) return nil;
    id stack = SpliceKit_mixerBusEffectStackForObject(object);
    NSInteger index = SpliceKit_mixerIndexOfEffectInStack(stack, effect);
    if (index == NSNotFound) return nil;
    if (outStack) *outStack = stack;
    if (outIndex) *outIndex = index;
    return effect;
}

id SpliceKit_mixerTrackedEffectForObject(NSMutableDictionary *entry, id object,
                                        id *outStack, NSInteger *outEffectIndex) {
    for (SpliceKitMixerBusInstance *instance in entry[@"instances"]) {
        if (instance.object == object) {
            return SpliceKit_mixerResolveBusInstance(instance, object, outStack, outEffectIndex);
        }
    }
    return nil;
}

id SpliceKit_mixerFirstManagedEffectInstance(NSMutableDictionary *entry, id *outStack, NSInteger *outEffectIndex) {
    for (SpliceKitMixerBusInstance *instance in entry[@"instances"]) {
        id effect = SpliceKit_mixerResolveBusInstance(instance, instance.object, outStack, outEffectIndex);
        if (effect) return effect;
    }
    return nil;
}

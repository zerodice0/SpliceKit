//
//  SpliceKitTransitionsTimeline.m
//  Small timeline helpers shared by the transition and browser commands.
//

#import "SpliceKitServerInternal.h"

BOOL SpliceKit_sendTimelineSimpleAction(id timeline, NSString *selectorName) {
    if (!timeline || selectorName.length == 0) return NO;
    SEL sel = NSSelectorFromString(selectorName);
    if (![timeline respondsToSelector:sel]) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(timeline, sel, nil);
    return YES;
}

static NSUInteger SpliceKit_countTransitions(id storyline, Class transitionClass) {
    if (![storyline respondsToSelector:@selector(containedItems)]) return 0;
    NSArray *items = ((id (*)(id, SEL))objc_msgSend)(storyline, @selector(containedItems));
    if (![items isKindOfClass:[NSArray class]]) return 0;
    NSUInteger count = 0;
    for (id item in items) {
        if ([item isKindOfClass:transitionClass]) count++;
        if (![item respondsToSelector:@selector(anchoredItems)]) continue;
        for (id connected in ((id (*)(id, SEL))objc_msgSend)(item, @selector(anchoredItems))) {
            if (![connected respondsToSelector:@selector(isSpine)] ||
                !((BOOL (*)(id, SEL))objc_msgSend)(connected, @selector(isSpine))) continue;
            count += SpliceKit_countTransitions(connected, transitionClass);
        }
    }
    return count;
}

// Counts the primary storyline and the storylines connected to it.
NSUInteger SpliceKit_transitionCount(id timeline) {
    Class transitionClass = objc_getClass("FFAnchoredTransition");
    if (!transitionClass || ![timeline respondsToSelector:@selector(sequence)]) return 0;
    id root = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
    if ([root respondsToSelector:@selector(primaryObject)]) {
        root = ((id (*)(id, SEL))objc_msgSend)(root, @selector(primaryObject));
    }
    return SpliceKit_countTransitions(root, transitionClass);
}

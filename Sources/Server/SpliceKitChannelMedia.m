//
//  SpliceKitChannelMedia.m
//  Puts a clip or a media file into a media well or a drop zone.
//

#import "SpliceKitChannelsInternal.h"

@protocol SpliceKitDropPasteboard <NSObject>
- (instancetype)initWithName:(NSString *)name;
- (BOOL)writeRangesOfMedia:(NSArray *)ranges options:(NSDictionary *)options;
- (BOOL)writeAnchoredObjects:(NSArray *)items userInfo:(NSDictionary *)info options:(NSDictionary *)options;
- (BOOL)hasEdits:(id)options;
- (BOOL)hasMedia:(BOOL)allowFiles;
- (NSArray *)newEditsWithProject:(id)project mediaByReferenceOnly:(BOOL)reference options:(id)options NS_RETURNS_RETAINED;
- (NSArray *)newMediaWithSequence:(id)sequence fromURL:(NSURL *)url options:(id)options NS_RETURNS_RETAINED;
@end

// Writes `source` (a clip, or the URL of a file) to a private pasteboard and reads it back, as a drag does.
static id SpliceKit_dropObject(id source, id sequence) {
    NSPasteboard *pasteboard = [NSPasteboard pasteboardWithUniqueName];
    @try {
        id<SpliceKitDropPasteboard> board = [(id<SpliceKitDropPasteboard>)[objc_getClass("FFPasteboard") alloc]
            initWithName:pasteboard.name];
        if ([source isKindOfClass:[NSURL class]]) {
            [pasteboard writeObjects:@[source]];
        } else if ([source isKindOfClass:objc_getClass("FFAnchoredSequence")]) {
            id range = SpliceKit_mediaRangeObject(source, SpliceKit_clipRangeForItem(source));
            if (range) [board writeRangesOfMedia:@[range] options:nil];
        } else {
            [board writeAnchoredObjects:@[source] userInfo:nil options:nil];
        }
        if ([board hasEdits:nil]) {
            id edit = [board newEditsWithProject:SpliceKit_channelObject(sequence, @selector(project))
                            mediaByReferenceOnly:YES options:nil].firstObject;
            BOOL isWrapper = [SpliceKit_channelObject(edit, @selector(displayName)) isEqual:@"__timelineContainerClip"];
            return isWrapper ? SpliceKit_channelArray(edit, @selector(containedItems)).firstObject : edit;
        }
        if (![board hasMedia:YES]) return nil;
        id range = [board newMediaWithSequence:sequence fromURL:nil options:nil].firstObject;
        return SpliceKit_channelObject(range, @selector(object));
    } @finally {
        [pasteboard releaseGlobally];
    }
}

static BOOL SpliceKit_hasMagneticMask(id item) {
    if ([item isKindOfClass:objc_getClass("FFAnchoredSequence")]) item = SpliceKit_channelObject(item, @selector(primaryObject));
    for (id stack in SpliceKit_itemStacks(item)) {
        for (id effect in SpliceKit_channelArray(stack, @selector(effects))) {
            for (id mask in SpliceKit_channelArray(effect, @selector(masks))) {
                if ([mask isKindOfClass:objc_getClass("FFSegmentationMask")]) return YES;
            }
        }
    }
    NSArray *parts = [SpliceKit_channelArray(item, @selector(containedItems))
        arrayByAddingObjectsFromArray:SpliceKit_channelArray(item, @selector(anchoredItems))];
    for (id part in parts) if (SpliceKit_hasMagneticMask(part)) return YES;
    return NO;
}

NSString *SpliceKit_writeMedia(id channel, id value) {
    id copy = nil;
    if (value != NSNull.null) {
        id source = SpliceKit_jsonString([value isKindOfClass:[NSDictionary class]] ? value[@"handle"] : value);
        id owner = SpliceKit_channelObject(channel, @selector(containingAnchoredObject));
        id sequence = SpliceKit_channelObject(owner, @selector(sequence));
        if (!sequence) return @"Only effects in the open project have media wells to fill";
        if ([source isAbsolutePath]) {
            if (![NSFileManager.defaultManager fileExistsAtPath:source]) return @"The media file does not exist";
            // This returns the imported clip itself. Putting that into the project would mix the
            // stores of the project and the event, and Final Cut Pro could no longer save the library.
            source = SpliceKit_dropObject([NSURL fileURLWithPath:source], sequence);
            if (!source) return @"Final Cut Pro could not import the media file";
        } else {
            source = source ? SpliceKit_resolveHandle(source) : nil;
        }
        Class sequenceClass = objc_getClass("FFAnchoredSequence");
        if (![source isKindOfClass:sequenceClass] && ![source isKindOfClass:objc_getClass("FFAnchoredObject")]) {
            return @"Expected a clip handle, the path of a media file, or null";
        }
        copy = SpliceKit_dropObject(source, sequence);
        // Final Cut Pro quits when it draws the thumbnail of such a clip in the inspector.
        if (SpliceKit_hasMagneticMask(copy)) return @"A clip with a Magnetic Mask cannot fill a media well";
        if ([copy isKindOfClass:sequenceClass]) copy = SpliceKit_channelObject(copy, @selector(primaryObject));
        if (!copy || !((BOOL (*)(id, SEL, id))objc_msgSend)(channel, @selector(canAcceptAnchoredObject:), copy)) {
            return @"This media well does not accept that clip";
        }
    }
    ((void (*)(id, SEL, id))objc_msgSend)(channel, @selector(setAnchoredObject:), copy);
    return nil;
}

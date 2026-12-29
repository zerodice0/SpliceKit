//
//  SpliceKitChannelData.m
//  Values that a plugin stores as data. Plugins write them with a keyed archiver, usually one
//  string or number, and often with classes that exist only in the plugin's own process.
//  So this edits the archive's property list instead of unarchiving it.
//

#import "SpliceKitChannelsInternal.h"
#import <dlfcn.h>

// The archive refers to its objects by index. CoreFoundation reads and writes these references.
static NSNumber *SpliceKit_archiveIndex(id value) {
    static CFTypeID (*type)(void);
    static uint32_t (*index)(CFTypeRef);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        type = dlsym(RTLD_DEFAULT, "_CFKeyedArchiverUIDGetTypeID");
        index = dlsym(RTLD_DEFAULT, "_CFKeyedArchiverUIDGetValue");
    });
    if (!type || !index || !value || CFGetTypeID((__bridge CFTypeRef)value) != type()) return nil;
    return @(index((__bridge CFTypeRef)value));
}

static id SpliceKit_archiveReference(NSUInteger index) {
    CFTypeRef (*create)(CFAllocatorRef, uint32_t) = dlsym(RTLD_DEFAULT, "_CFKeyedArchiverUIDCreate");
    return create ? CFBridgingRelease(create(NULL, (uint32_t)index)) : nil;
}

static NSMutableDictionary *SpliceKit_archive(NSData *data) {
    id archive = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainers
                                                            format:NULL error:NULL];
    BOOL isArchive = [archive isKindOfClass:[NSDictionary class]] &&
        [archive[@"$top"] isKindOfClass:[NSDictionary class]] && [archive[@"$objects"] isKindOfClass:[NSArray class]];
    return isArchive ? archive : nil;
}

// Collects each string and number with its path. `holder` is the mutable container it is stored in.
static void SpliceKit_archiveValues(id holder, NSString *path, NSArray *objects, NSUInteger depth,
                                    void (^found)(NSString *path, id value, NSMutableDictionary *holder, NSString *key)) {
    if (depth > 8 || ![holder isKindOfClass:[NSDictionary class]]) return;
    NSArray *keys = holder[@"NS.keys"], *items = holder[@"NS.objects"];
    for (NSString *key in [[holder allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        if ([key isEqualToString:@"$class"]) continue;
        id value = holder[key];
        NSNumber *index = SpliceKit_archiveIndex(value);
        if (index) value = index.unsignedIntegerValue < objects.count ? objects[index.unsignedIntegerValue] : nil;
        if ([value isEqual:@"$null"]) continue;
        NSString *valuePath = path.length ? [path stringByAppendingFormat:@"/%@", key] : key;
        if ([value isKindOfClass:[NSString class]] || [value isKindOfClass:[NSNumber class]]) {
            found(valuePath, value, holder, key);
        } else {
            SpliceKit_archiveValues(value, valuePath, objects, depth + 1, found);
        }
    }
    if (![keys isKindOfClass:[NSArray class]] || ![items isKindOfClass:[NSArray class]]) return;
    for (NSUInteger i = 0; i < MIN(keys.count, items.count); i++) {
        NSUInteger nameIndex = SpliceKit_archiveIndex(keys[i]).unsignedIntegerValue;
        NSUInteger valueIndex = SpliceKit_archiveIndex(items[i]).unsignedIntegerValue;
        if (nameIndex >= objects.count || valueIndex >= objects.count) continue;
        // The entry's holder is a one-value dictionary, so nested objects read the same way.
        SpliceKit_archiveValues(@{[objects[nameIndex] description]: items[i]}, path, objects, depth + 1,
                                ^(NSString *entryPath, id value, NSMutableDictionary *holder, NSString *key) {
            found(entryPath, value, [holder isKindOfClass:[NSMutableDictionary class]] ? holder : nil, key);
        });
    }
}

id SpliceKit_dataValue(id channel, CMTime time) {
    id data = ((id (*)(id, SEL, CMTime))objc_msgSend)(channel, @selector(pluginDataAtTime:), time);
    if (!data) return nil;
    NSMutableDictionary *row = [NSMutableDictionary dictionary];
    if (![data isKindOfClass:[NSData class]]) {
        row[@"class"] = NSStringFromClass([data class]);
        row[@"description"] = [data description] ?: @"";
        data = [data conformsToProtocol:@protocol(NSCoding)]
            ? [NSKeyedArchiver archivedDataWithRootObject:data requiringSecureCoding:NO error:NULL] : nil;
        if (data) row[@"archive"] = [data base64EncodedStringWithOptions:0];
        return row;
    }
    row[@"base64"] = [data base64EncodedStringWithOptions:0];
    NSDictionary *archive = SpliceKit_archive(data);
    if (!archive) return row;
    NSMutableDictionary *content = [NSMutableDictionary dictionary];
    SpliceKit_archiveValues(archive[@"$top"], @"", archive[@"$objects"], 0,
                            ^(NSString *path, id value, NSMutableDictionary *holder, NSString *key) { content[path] = value; });
    if (content.count) row[@"content"] = content;
    return row;
}

// Changes values inside the stored archive, and leaves everything else in it as it was.
static NSString *SpliceKit_changedArchive(NSData *data, id value, NSData **changed) {
    NSMutableDictionary *archive = [data isKindOfClass:[NSData class]] ? SpliceKit_archive(data) : nil;
    if (!archive) return @"This data can only be replaced as {\"base64\": …}";
    NSMutableArray *objects = archive[@"$objects"];
    NSMutableDictionary *slots = [NSMutableDictionary dictionary];
    SpliceKit_archiveValues(archive[@"$top"], @"", objects, 0,
                            ^(NSString *path, id current, NSMutableDictionary *holder, NSString *key) {
        if (holder) slots[path] = @[holder, key, current];
    });
    NSString *paths = [[slots.allKeys sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "];
    NSDictionary *changes = [value isKindOfClass:[NSDictionary class]] ? value : nil;
    if (!changes) {
        if (slots.count != 1) return [@"This data holds several values. Set them with {\"content\": …}: " stringByAppendingString:paths];
        changes = @{slots.allKeys.firstObject: value};
    }
    for (NSString *path in changes) {
        NSArray *slot = slots[path];
        if (!slot) return [NSString stringWithFormat:@"The data has no value '%@'. It has: %@", path, paths];
        id replacement = [slot[2] isKindOfClass:[NSString class]] ? SpliceKit_jsonString(changes[path])
                                                                  : SpliceKit_jsonNumber(changes[path]);
        if (!replacement) return [NSString stringWithFormat:@"%@ holds a %@", path,
                                  [slot[2] isKindOfClass:[NSString class]] ? @"string" : @"number"];
        id stored = slot[0][slot[1]];
        if (SpliceKit_archiveIndex(stored)) {
            // Other values can share the old object, so point this one at a new object.
            id reference = SpliceKit_archiveReference(objects.count);
            if (!reference) return @"This version of macOS does not support editing the data";
            [objects addObject:replacement];
            replacement = reference;
        }
        slot[0][slot[1]] = replacement;
    }
    NSError *error = nil;
    *changed = [NSPropertyListSerialization dataWithPropertyList:archive format:NSPropertyListBinaryFormat_v1_0
                                                         options:0 error:&error];
    return *changed ? nil : error.localizedDescription ?: @"The data could not be written";
}

NSString *SpliceKit_writeData(id channel, id value, CMTime time) {
    NSDictionary *fields = [value isKindOfClass:[NSDictionary class]] ? value : nil;
    NSString *archive = SpliceKit_jsonString(fields[@"archive"]);
    NSString *encoded = archive ?: SpliceKit_jsonString(fields[@"base64"]);
    id object = encoded ? [[NSData alloc] initWithBase64EncodedString:encoded options:0] : nil;
    if (encoded && !object) return @"The value is not valid base64";
    if (archive) {
        NSKeyedUnarchiver *reader = [[NSKeyedUnarchiver alloc] initForReadingFromData:object error:NULL];
        reader.requiresSecureCoding = NO;
        object = [reader decodeObjectForKey:NSKeyedArchiveRootObjectKey];
        if (!object) return @"The archive could not be read";
    }
    if (!object) {
        id content = fields ? fields[@"content"] : value;
        if (!content || content == NSNull.null) return @"Expected a value, {\"content\": …}, {\"base64\": …}, or {\"archive\": …}";
        id current = ((id (*)(id, SEL, CMTime))objc_msgSend)(channel, @selector(pluginDataAtTime:), time);
        NSData *changed = nil;
        NSString *error = SpliceKit_changedArchive(current, content, &changed);
        if (error) return error;
        object = changed;
    }
    ((void (*)(id, SEL, id, CMTime))objc_msgSend)(channel, @selector(setPluginData:atTime:), object, time);
    return nil;
}

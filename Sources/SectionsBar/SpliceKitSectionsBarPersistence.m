//
//  SpliceKitSectionsBarPersistence.m
//  Defines the section model and saves and loads sections for each library timeline.
//

#import "SpliceKitSectionsBarInternal.h"

@implementation SpliceKitSection

- (double)duration { return _endTime - _startTime; }

- (NSDictionary *)toDict {
    CGFloat r, g, b, a;
    NSColor *rgb = [_color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
    [rgb getRed:&r green:&g blue:&b alpha:&a];
    return @{
        @"label": _label ?: @"",
        @"start": @(_startTime),
        @"end": @(_endTime),
        @"color": @{@"r": @(r), @"g": @(g), @"b": @(b)},
        @"id": _sectionId ?: @"",
    };
}

+ (NSColor *)colorFromDict:(NSDictionary *)dict {
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    NSNumber *r = SpliceKit_jsonNumber(dict[@"r"]);
    NSNumber *g = SpliceKit_jsonNumber(dict[@"g"]);
    NSNumber *b = SpliceKit_jsonNumber(dict[@"b"]);
    if (!r || !g || !b) return nil;
    return [NSColor colorWithSRGBRed:MIN(MAX(r.doubleValue, 0), 1)
                               green:MIN(MAX(g.doubleValue, 0), 1)
                                blue:MIN(MAX(b.doubleValue, 0), 1) alpha:1.0];
}

+ (instancetype)fromDict:(NSDictionary *)d {
    if (![d isKindOfClass:[NSDictionary class]]) return nil;
    NSNumber *start = SpliceKit_jsonNumber(d[@"start"]);
    NSNumber *end = SpliceKit_jsonNumber(d[@"end"]);
    if (!start || !end || end.doubleValue <= start.doubleValue ||
        !isfinite(end.doubleValue - start.doubleValue)) return nil;

    SpliceKitSection *s = [[SpliceKitSection alloc] init];
    s.label = SpliceKit_jsonString(d[@"label"]) ?: @"Section";
    s.startTime = start.doubleValue;
    s.endTime = end.doubleValue;
    s.sectionId = SpliceKit_jsonString(d[@"id"]) ?: [[NSUUID UUID] UUIDString];
    s.color = [self colorFromDict:d[@"color"]] ?: [self defaultColorForLabel:s.label];
    return s;
}

+ (NSColor *)defaultColorForLabel:(NSString *)label {
    NSString *l = [label lowercaseString];
    // Strip trailing numbers
    while (l.length > 0 && [[NSCharacterSet decimalDigitCharacterSet] characterIsMember:[l characterAtIndex:l.length-1]])
        l = [l substringToIndex:l.length-1];
    if ([l hasPrefix:@"intro"])     return [NSColor colorWithSRGBRed:0.40 green:0.50 blue:0.60 alpha:1.0];
    if ([l hasPrefix:@"outro"])     return [NSColor colorWithSRGBRed:0.40 green:0.50 blue:0.60 alpha:1.0];
    if ([l hasPrefix:@"verse"])     return [NSColor colorWithSRGBRed:0.22 green:0.50 blue:0.85 alpha:1.0];
    if ([l hasPrefix:@"chorus"])    return [NSColor colorWithSRGBRed:0.92 green:0.55 blue:0.12 alpha:1.0];
    if ([l hasPrefix:@"bridge"])    return [NSColor colorWithSRGBRed:0.58 green:0.28 blue:0.75 alpha:1.0];
    if ([l hasPrefix:@"drop"])      return [NSColor colorWithSRGBRed:0.90 green:0.18 blue:0.18 alpha:1.0];
    if ([l hasPrefix:@"pre"])       return [NSColor colorWithSRGBRed:0.75 green:0.45 blue:0.18 alpha:1.0];
    if ([l hasPrefix:@"breakdown"]) return [NSColor colorWithSRGBRed:0.25 green:0.60 blue:0.55 alpha:1.0];
    return [NSColor colorWithSRGBRed:0.50 green:0.50 blue:0.55 alpha:1.0];
}

@end

@implementation SpliceKitSectionsBarView (Persistence)

#pragma mark - Section Data
- (void)setSectionsFromArray:(NSArray<NSDictionary *> *)arr {
    [_sections removeAllObjects];
    for (NSDictionary *d in arr) {
        SpliceKitSection *section = [SpliceKitSection fromDict:d];
        if (section) [_sections addObject:section];
    }
    [self closeGaps];
    [self rebuildLayers];
}

- (NSArray<NSDictionary *> *)sectionsAsArray {
    NSMutableArray *arr = [NSMutableArray array];
    for (SpliceKitSection *s in _sections) {
        [arr addObject:[s toDict]];
    }
    return arr;
}

#pragma mark - Persistence (saved inside FCP library bundle)

// Returns the path to the sections JSON file inside the FCP library bundle.
// Format: <library.fcpbundle>/SpliceKit/<sequence-uid>.sections.json
// This ensures sections travel with the library when it's moved or shared.
- (NSString *)sectionsFilePath {
    id tm = SpliceKit_getActiveTimelineModule();
    if (!tm) return nil;
    id sequence = ((id (*)(id, SEL))objc_msgSend)(tm, @selector(sequence));
    if (!sequence) return nil;

    // Get the sequence's unique identifier — try multiple selectors
    // to find a truly unique ID that won't collide across projects.
    NSString *seqUID = nil;
    for (NSString *selName in @[@"uid", @"uniqueIdentifier", @"identifier", @"uuid"]) {
        SEL sel = NSSelectorFromString(selName);
        if ([sequence respondsToSelector:sel]) {
            id val = ((id (*)(id, SEL))objc_msgSend)(sequence, sel);
            if ([val isKindOfClass:[NSString class]] && [(NSString *)val length] > 0) {
                seqUID = val;
                break;
            }
        }
    }
    // Fallback: use displayName + a hash of the library path for uniqueness
    if (!seqUID) {
        SEL dnSel = NSSelectorFromString(@"displayName");
        NSString *name = [sequence respondsToSelector:dnSel]
            ? ((id (*)(id, SEL))objc_msgSend)(sequence, dnSel) : @"unknown";
        seqUID = [NSString stringWithFormat:@"%@-%lx", name, (unsigned long)[sequence hash]];
    }
    if (!seqUID) return nil;

    // Find the library URL by walking: sequence → library → URL
    id library = nil;
    SEL libSel = NSSelectorFromString(@"library");
    if ([sequence respondsToSelector:libSel]) {
        library = ((id (*)(id, SEL))objc_msgSend)(sequence, libSel);
    }
    if (!library) {
        library = [SpliceKit_activeLibraries() firstObject];
    }

    NSURL *libURL = nil;
    SEL urlSel = NSSelectorFromString(@"URL");
    if (library && [library respondsToSelector:urlSel]) {
        libURL = ((id (*)(id, SEL))objc_msgSend)(library, urlSel);
    }
    if (!libURL) {
        // Fallback to Application Support
        NSString *fallback = [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/SpliceKit/sections"];
        [[NSFileManager defaultManager] createDirectoryAtPath:fallback
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        return [fallback stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@.sections.json", seqUID]];
    }

    // Create SpliceKit subfolder inside the library bundle
    NSString *skDir = [[libURL path] stringByAppendingPathComponent:@"SpliceKit"];
    [[NSFileManager defaultManager] createDirectoryAtPath:skDir
                              withIntermediateDirectories:YES attributes:nil error:nil];

    return [skDir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.sections.json", seqUID]];
}

- (void)saveSections {
    NSString *path = [self sectionsFilePath];
    if (!path) return;

    NSArray *arr = [self sectionsAsArray];
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:arr
                                                  options:NSJSONWritingPrettyPrinted
                                                    error:&error];
    if (data) {
        [data writeToFile:path atomically:YES];
        SpliceKit_log(@"[Sections] Saved %lu sections to %@", (unsigned long)arr.count, path);
    }
}

- (void)loadSections {
    NSString *path = [self sectionsFilePath];
    if (!path) return;

    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return;

    NSError *error = nil;
    NSArray *arr = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    if ([arr isKindOfClass:[NSArray class]] && arr.count > 0) {
        [self setSectionsFromArray:arr];
        SpliceKit_log(@"[Sections] Loaded %lu sections from %@", (unsigned long)arr.count, path);
    }
}

@end

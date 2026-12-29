//
//  SpliceKitChannels.m
//  Describes and finds Final Cut Pro parameter channels and reads their values.
//

#import "SpliceKitChannelsInternal.h"

static const unsigned long long SpliceKitChannelHiddenFlag = 0x20;
// The inspector dims this control, and the channel ignores new values.
static const unsigned long long SpliceKitChannelLockedFlag = 0x4;

id SpliceKit_channelObject(id object, SEL selector) {
    return [object respondsToSelector:selector] ? ((SpliceKitGetObject)objc_msgSend)(object, selector) : nil;
}

BOOL SpliceKit_channelBool(id object, SEL selector) {
    return [object respondsToSelector:selector] && ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

static BOOL SpliceKit_isChannelClass(id channel, const char *name) {
    Class cls = objc_getClass(name);
    return cls && [channel isKindOfClass:cls];
}

NSArray *SpliceKit_channelChildren(id channel) {
    if (!SpliceKit_isChannelClass(channel, "CHChannelFolder")) return @[];
    NSArray *children = SpliceKit_channelObject(channel, @selector(children));
    return [children isKindOfClass:[NSArray class]] ? children : @[];
}

unsigned int SpliceKit_channelID(id channel) {
    return ((unsigned int (*)(id, SEL))objc_msgSend)(channel, @selector(channelID));
}

NSArray *SpliceKit_channelArray(id object, SEL selector) {
    id value = SpliceKit_channelObject(object, selector);
    if ([value isKindOfClass:[NSSet class]]) value = [value allObjects];
    return [value isKindOfClass:[NSArray class]] ? value : @[];
}

NSString *SpliceKit_channelPath(id channel, id root) {
    NSMutableArray *parts = [NSMutableArray array];
    for (id each = channel; each && ![each isEqual:root]; each = SpliceKit_channelObject(each, @selector(parent))) {
        [parts insertObject:@(SpliceKit_channelID(each)).stringValue atIndex:0];
    }
    return [parts componentsJoinedByString:@"/"];
}

static BOOL SpliceKit_channelFlag(id channel, unsigned long long flag) {
    return ((BOOL (*)(id, SEL, unsigned long long))objc_msgSend)(channel, @selector(testFlag:), flag);
}

BOOL SpliceKit_channelIsHidden(id channel) {
    return SpliceKit_channelFlag(channel, SpliceKitChannelHiddenFlag);
}

BOOL SpliceKit_channelIsLocked(id channel) {
    return SpliceKit_channelFlag(channel, SpliceKitChannelLockedFlag);
}

NSString *SpliceKit_channelKind(id channel) {
    static const struct { const char *name; NSString *__unsafe_unretained kind; } kinds[] = {
        {"FFMediaRefChannel", @"media"}, {"CHChannelButton", @"button"}, {"CHChannelText", @"text"},
        {"CHChannelEnum", @"enum"}, {"CHChannelBlindData", @"data"}, {"CHChannelBool", @"bool"},
        {"CHChannelIntegral", @"integer"}, {"CHChannelDouble", @"number"}, {"CHChannelCurve", @"curve"},
        {"CHChannelColorNoAlpha", @"color"}, {"CHChannelTextFont", @"font"},
    };
    for (size_t i = 0; i < sizeof(kinds) / sizeof(kinds[0]); i++) {
        if (SpliceKit_isChannelClass(channel, kinds[i].name)) return kinds[i].kind;
    }
    if (!SpliceKit_isChannelClass(channel, "CHChannelFolder")) return @"other";
    if (!SpliceKit_isChannelClass(channel, "CHCompoundChannel")) return @"group";
    // A compound of plain values, such as a position, reads and writes as one parameter.
    for (id child in SpliceKit_channelChildren(channel)) {
        if (![@[@"bool", @"integer", @"number", @"enum"] containsObject:SpliceKit_channelKind(child)]) return @"group";
    }
    return @"compound";
}

static const double SpliceKitSilence = -96;

// Final Cut Pro stores angles in radians and audio levels as gain, and shows degrees and decibels.
double SpliceKit_channelDisplayValue(id channel, double raw) {
    if (SpliceKit_isChannelClass(channel, "CHChannelAngle")) return raw * 180.0 / M_PI;
    if (SpliceKit_isChannelClass(channel, "CHChannelDecibel")) return raw > 0 ? MAX(SpliceKitSilence, 20 * log10(raw)) : SpliceKitSilence;
    return raw;
}

double SpliceKit_channelRawValue(id channel, double shown) {
    if (SpliceKit_isChannelClass(channel, "CHChannelAngle")) return shown * M_PI / 180.0;
    if (SpliceKit_isChannelClass(channel, "CHChannelDecibel")) return shown > SpliceKitSilence ? pow(10, shown / 20) : 0;
    return shown;
}

static NSNumber *SpliceKit_finite(double value) {
    return isfinite(value) ? @(value) : nil;
}

static id SpliceKit_colorValue(id channel, CMTime time) {
    double red = 0, green = 0, blue = 0, alpha = 0;
    if (SpliceKit_isChannelClass(channel, "CHChannelColor")) {
        ((void (*)(id, SEL, CMTime, double *, double *, double *, double *))objc_msgSend)(
            channel, @selector(getColorAtTime:curveRed:curveGreen:curveBlue:curveAlpha:),
            time, &red, &green, &blue, &alpha);
        return @[@(red), @(green), @(blue), @(alpha)];
    }
    ((void (*)(id, SEL, CMTime, double *, double *, double *))objc_msgSend)(
        channel, @selector(getColorAtTime:curveRed:curveGreen:curveBlue:), time, &red, &green, &blue);
    return @[@(red), @(green), @(blue)];
}

NSArray *SpliceKit_channelCurves(id channel) {
    if (!SpliceKit_isChannelClass(channel, "CHChannelFolder")) return @[channel];
    NSMutableArray *curves = [NSMutableArray array];
    for (id child in SpliceKit_channelChildren(channel)) [curves addObjectsFromArray:SpliceKit_channelCurves(child)];
    return curves;
}

// Final Cut Pro can crash with endless recursion when it reads some animated channels at an indefinite
// time, so without a time these use their first keyframe.
static CMTime SpliceKit_readTime(id channel, CMTime time) {
    if (!CMTIME_IS_INDEFINITE(time)) return time;
    for (id curve in SpliceKit_channelCurves(channel)) {
        if (!SpliceKit_isChannelClass(curve, "CHChannel")) continue;
        void *key = ((void *(*)(id, SEL))objc_msgSend)(curve, @selector(firstKeyframe));
        CMTime first = kCMTimeInvalid;
        double value = 0;
        if (key && ((BOOL (*)(id, SEL, void *, CMTime *, double *))objc_msgSend)(
                curve, @selector(getKeyframe:time:value:), key, &first, &value)) return first;
    }
    return time;
}

id SpliceKit_parameterValue(id channel, NSString *kind, CMTime time) {
    if (![kind isEqualToString:@"compound"]) time = SpliceKit_readTime(channel, time);
    if ([kind isEqualToString:@"enum"]) {
        if (SpliceKit_isChannelClass(channel, "CHChannelDiscreteColor")) {
            return @(((int (*)(id, SEL))objc_msgSend)(channel, @selector(colorIndex)));
        }
        return @(((int (*)(id, SEL, CMTime))objc_msgSend)(channel, @selector(intValueAtTime:), time));
    }
    if ([kind isEqualToString:@"text"]) return SpliceKit_channelObject(channel, @selector(string));
    if ([kind isEqualToString:@"font"]) return SpliceKit_fontName(channel);
    if ([kind isEqualToString:@"color"]) return SpliceKit_colorValue(channel, time);
    if ([kind isEqualToString:@"data"]) return SpliceKit_dataValue(channel, time);
    if ([kind isEqualToString:@"media"]) {
        id source = SpliceKit_channelObject(channel, @selector(anchoredObject));
        return source ? @{@"handle": SpliceKit_storeHandle(source),
                          @"name": SpliceKit_channelObject(source, @selector(displayName)) ?: @""} : nil;
    }
    if ([kind isEqualToString:@"compound"]) {
        NSMutableDictionary *value = [NSMutableDictionary dictionary];
        for (id child in SpliceKit_channelChildren(channel)) {
            value[SpliceKit_channelObject(child, @selector(name)) ?: @""] =
                SpliceKit_parameterValue(child, SpliceKit_channelKind(child), time);
        }
        return value;
    }
    if (![@[@"bool", @"integer", @"number"] containsObject:kind]) return nil;
    double number = ((double (*)(id, SEL, CMTime))objc_msgSend)(channel, @selector(curveValueAsDoubleAtTime:), time);
    return [kind isEqualToString:@"bool"] ? @(number != 0) : SpliceKit_finite(SpliceKit_channelDisplayValue(channel, number));
}

CMTime SpliceKit_channelTime(id item, id container, double seconds) {
    CMTime time = CMTimeMakeWithSeconds(seconds, 720000);
    SEL convert = @selector(containerToLocalTimeIgnoreRounding:container:);
    if (!item || !container || ![item respondsToSelector:convert]) return kCMTimeInvalid;
    return ((CMTime (*)(id, SEL, CMTime, id))STRET_MSG)(item, convert, time, container);
}

static NSUInteger SpliceKit_keyframeCount(id channel) {
    NSUInteger count = 0;
    for (id curve in SpliceKit_channelCurves(channel)) {
        if (SpliceKit_isChannelClass(curve, "CHChannel")) {
            count += ((NSUInteger (*)(id, SEL))objc_msgSend)(curve, @selector(keyframeCount));
        }
    }
    return count;
}

NSArray *SpliceKit_channelKeyframes(id channel, id item, id container) {
    SEL toContainer = @selector(localToContainerTime:container:);
    NSMutableArray *rows = [NSMutableArray array];
    for (id curve in SpliceKit_channelCurves(channel)) {
        if (!SpliceKit_isChannelClass(curve, "CHChannel")) continue;
        void *key = ((void *(*)(id, SEL))objc_msgSend)(curve, @selector(firstKeyframe));
        while (key) {
            CMTime time = kCMTimeInvalid;
            double value = 0;
            if (!((BOOL (*)(id, SEL, void *, CMTime *, double *))objc_msgSend)(
                    curve, @selector(getKeyframe:time:value:), key, &time, &value)) break;
            NSMutableDictionary *row = [@{@"channel": SpliceKit_channelObject(curve, @selector(name)) ?: @"",
                @"channelID": @(SpliceKit_channelID(curve)), @"localTime": SpliceKit_finite(CMTimeGetSeconds(time)) ?: @0,
                @"value": SpliceKit_finite(SpliceKit_channelDisplayValue(curve, value)) ?: @0} mutableCopy];
            row[@"interpolation"] = @(((unsigned int (*)(id, SEL, void *))objc_msgSend)(
                curve, @selector(segmentInterpolation:), key));
            if (item && container && [item respondsToSelector:toContainer]) {
                CMTime timeline = ((CMTime (*)(id, SEL, CMTime, id))STRET_MSG)(item, toContainer, time, container);
                row[@"time"] = SpliceKit_finite(CMTimeGetSeconds(timeline));
            }
            [rows addObject:row];
            key = ((void *(*)(id, SEL, void *))objc_msgSend)(curve, @selector(nextKeyframe:), key);
        }
    }
    return rows;
}

NSNumber *SpliceKit_optionValue(id channel, id label, NSUInteger index) {
    NSDictionary *values = SpliceKit_channelObject(channel, @selector(intValuesForStrings));
    NSNumber *value = [values isKindOfClass:[NSDictionary class]] ? values[label] : nil;
    return value ?: @(((int (*)(id, SEL, int))objc_msgSend)(channel, @selector(intValueForIndex:), (int)index));
}

static void SpliceKit_addRange(id channel, NSString *kind, NSMutableDictionary *row) {
    if ([kind isEqualToString:@"enum"]) {
        NSArray *labels = SpliceKit_channelObject(channel, @selector(strings));
        NSMutableArray *options = [NSMutableArray array];
        NSUInteger index = 0;
        for (id label in labels) {
            NSNumber *value = SpliceKit_optionValue(channel, label, index++);
            if ([label isEqual:@"-"]) continue;  // A menu separator.
            [options addObject:@{@"label": [label description] ?: @"", @"value": value}];
        }
        row[@"options"] = options;
        row[@"default"] = @(((int (*)(id, SEL))objc_msgSend)(channel, @selector(defaultIntValue)));
        return;
    }
    if (![@[@"integer", @"number", @"bool"] containsObject:kind]) return;
    double (*read)(id, SEL) = (double (*)(id, SEL))objc_msgSend;
    double fallback = read(channel, @selector(defaultCurveValueAsDouble));
    if ([kind isEqualToString:@"bool"]) {
        row[@"default"] = @(fallback != 0);
        return;
    }
    row[@"default"] = SpliceKit_finite(SpliceKit_channelDisplayValue(channel, fallback));
    row[@"min"] = SpliceKit_finite(SpliceKit_channelDisplayValue(channel, read(channel, @selector(minCurveValueAsDouble))));
    row[@"max"] = SpliceKit_finite(SpliceKit_channelDisplayValue(channel, read(channel, @selector(maxCurveValueAsDouble))));
    if ([channel respondsToSelector:@selector(minUIDoubleValue)]) {
        row[@"uiMin"] = SpliceKit_finite(SpliceKit_channelDisplayValue(channel, read(channel, @selector(minUIDoubleValue))));
        row[@"uiMax"] = SpliceKit_finite(SpliceKit_channelDisplayValue(channel, read(channel, @selector(maxUIDoubleValue))));
    }
    if (SpliceKit_isChannelClass(channel, "CHChannelAngle")) row[@"unit"] = @"degrees";
    if (SpliceKit_isChannelClass(channel, "CHChannelDecibel")) row[@"unit"] = @"dB";
}

NSMutableDictionary *SpliceKit_describeChannel(id channel, NSString *path, NSString *label, CMTime time) {
    NSString *kind = SpliceKit_channelKind(channel);
    NSMutableDictionary *row = [@{@"path": path, @"label": label, @"kind": kind,
                                  @"class": NSStringFromClass([channel class])} mutableCopy];
    @try {
        row[@"value"] = SpliceKit_parameterValue(channel, kind, time);
        SpliceKit_addRange(channel, kind, row);
        NSUInteger keyframes = SpliceKit_keyframeCount(channel);
        if (keyframes) row[@"keyframes"] = @(keyframes);
        if (SpliceKit_channelIsLocked(channel)) row[@"locked"] = @YES;
        row[@"animatable"] = @(SpliceKit_channelBool(channel, @selector(allowsKeyframes)));
    } @catch (NSException *e) {
        row[@"error"] = e.reason ?: e.name;
    }
    return row;
}

static NSString *SpliceKit_joinLabel(NSString *label, NSString *name) {
    return label.length && name.length ? [label stringByAppendingFormat:@"/%@", name] : label.length ? label : name;
}

// Curves keep their vertices in child folders. A shape returns one array of vertices per outline.
static NSArray *SpliceKit_addressableChildren(id channel) {
    if (!SpliceKit_isChannelClass(channel, "CHChannelCurve")) return SpliceKit_channelChildren(channel);
    NSMutableArray *vertices = [NSMutableArray array];
    for (id each in SpliceKit_channelArray(channel, @selector(vertexChannelFolders))) {
        if ([each isKindOfClass:[NSArray class]]) [vertices addObjectsFromArray:each];
        else [vertices addObject:each];
    }
    return vertices;
}

void SpliceKit_describeChannels(id root, NSString *path, NSString *label, BOOL includeHidden,
                                CMTime time, NSMutableArray *rows) {
    for (id channel in SpliceKit_channelChildren(root)) {
        BOOL hidden = SpliceKit_channelIsHidden(channel);
        if (hidden && !includeHidden) continue;
        NSString *name = SpliceKit_channelObject(channel, @selector(name)) ?: @"";
        NSString *channelPath = [path stringByAppendingFormat:@"%@%u", path.length ? @"/" : @"",
                                 SpliceKit_channelID(channel)];
        NSString *channelLabel = SpliceKit_joinLabel(label, name);
        NSString *kind = SpliceKit_channelKind(channel);
        if (![kind isEqualToString:@"group"]) {
            NSMutableDictionary *row = SpliceKit_describeChannel(channel, channelPath, channelLabel, time);
            if (hidden) row[@"hidden"] = @YES;
            [rows addObject:row];
        }
        if ([kind isEqualToString:@"group"]) {
            SpliceKit_describeChannels(channel, channelPath, channelLabel, includeHidden, time, rows);
        } else if ([kind isEqualToString:@"curve"]) {
            for (id vertex in SpliceKit_addressableChildren(channel)) {
                NSString *vertexPath = [channelPath stringByAppendingFormat:@"/%u", SpliceKit_channelID(vertex)];
                NSString *vertexLabel = [channelLabel stringByAppendingFormat:@"/%@",
                                         SpliceKit_channelObject(vertex, @selector(name)) ?: @""];
                SpliceKit_describeChannels(vertex, vertexPath, vertexLabel, includeHidden, time, rows);
            }
        }
    }
}

static void SpliceKit_walk(id folder, NSMutableArray *chain, void (^visit)(id channel, NSArray *chain)) {
    for (id channel in SpliceKit_addressableChildren(folder)) {
        [chain addObject:channel];
        visit(channel, chain);
        SpliceKit_walk(channel, chain, visit);
        [chain removeLastObject];
    }
}

void SpliceKit_walkChannels(id root, void (^visit)(id channel, NSArray *chain)) {
    SpliceKit_walk(root, [NSMutableArray array], visit);
}

NSString *SpliceKit_chainPath(NSArray *chain) {
    NSMutableArray *parts = [NSMutableArray array];
    for (id channel in chain) [parts addObject:@(SpliceKit_channelID(channel)).stringValue];
    return [parts componentsJoinedByString:@"/"];
}

NSString *SpliceKit_chainLabel(NSArray *chain) {
    NSString *label = @"";
    for (id channel in chain) label = SpliceKit_joinLabel(label, SpliceKit_channelObject(channel, @selector(name)) ?: @"");
    return label;
}

static void SpliceKit_findLabels(id root, NSString *wanted, NSMutableArray *exact, NSMutableArray *partial) {
    NSString *ending = [@"/" stringByAppendingString:wanted.lowercaseString];
    NSStringCompareOptions atEnd = NSCaseInsensitiveSearch | NSAnchoredSearch | NSBackwardsSearch;
    SpliceKit_walkChannels(root, ^(id channel, NSArray *chain) {
        // A large template has thousands of channels, so build labels only for likely matches.
        NSString *name = SpliceKit_channelObject(channel, @selector(name)) ?: @"";
        if (name.length && [wanted rangeOfString:name options:atEnd].location == NSNotFound &&
            [name rangeOfString:ending options:atEnd].location == NSNotFound) return;
        NSString *label = SpliceKit_chainLabel(chain);
        BOOL isExact = [label caseInsensitiveCompare:wanted] == NSOrderedSame;
        if (!isExact && ![label.lowercaseString hasSuffix:ending]) return;
        [isExact ? exact : partial addObject:@{@"channel": channel, @"path": SpliceKit_chainPath(chain), @"label": label}];
    });
}

id SpliceKit_findChannel(id root, NSString *address, NSString **path, NSString **error) {
    NSCharacterSet *nonPath = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789/"] invertedSet];
    if (address.length && [address rangeOfCharacterFromSet:nonPath].location == NSNotFound) {
        id channel = root;
        for (NSString *part in [address componentsSeparatedByString:@"/"]) {
            id next = nil;
            for (id child in SpliceKit_addressableChildren(channel)) {
                if (SpliceKit_channelID(child) == (unsigned int)part.longLongValue) { next = child; break; }
            }
            if (!(channel = next)) break;
        }
        if (channel) {
            *path = address;
            return channel;
        }
    }
    NSMutableArray *exact = [NSMutableArray array], *partial = [NSMutableArray array];
    SpliceKit_findLabels(root, address, exact, partial);
    NSArray *matches = exact.count ? exact : partial;
    if (matches.count == 1) {
        *path = matches[0][@"path"];
        return matches[0][@"channel"];
    }
    if (!matches.count) {
        *error = [NSString stringWithFormat:@"No parameter matches '%@'", address];
        return nil;
    }
    NSMutableArray *paths = [NSMutableArray array];
    for (NSDictionary *match in matches) {
        if (paths.count == 8) { [paths addObject:@"…"]; break; }
        [paths addObject:[NSString stringWithFormat:@"%@ (%@)", match[@"path"], match[@"label"]]];
    }
    *error = [NSString stringWithFormat:@"'%@' matches %lu parameters. Use a path: %@", address,
              (unsigned long)matches.count, [paths componentsJoinedByString:@", "]];
    return nil;
}

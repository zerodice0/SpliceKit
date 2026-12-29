//
//  SpliceKitChannelsWrite.m
//  Writes values of every type to Final Cut Pro parameter channels.
//

#import "SpliceKitChannelsInternal.h"

static NSString *SpliceKit_writeNumber(id channel, NSString *kind, id value, CMTime time) {
    NSNumber *number = SpliceKit_jsonNumber(value);
    if (!number) return [NSString stringWithFormat:@"Expected a %@ value", kind];
    double raw = SpliceKit_channelRawValue(channel, number.doubleValue);
    if ([kind isEqualToString:@"integer"] && raw != floor(raw)) return @"Expected a whole number";
    double (*read)(id, SEL) = (double (*)(id, SEL))objc_msgSend;
    double minimum = read(channel, @selector(minCurveValueAsDouble));
    double maximum = read(channel, @selector(maxCurveValueAsDouble));
    // Allow for rounding when a client sends back a value it has read.
    double slack = 1e-9 * MAX(1.0, fabs(raw));
    if (raw < minimum - slack || raw > maximum + slack) {
        return [NSString stringWithFormat:@"%@ is outside the allowed range", number];
    }
    ((void (*)(id, SEL, double, CMTime, unsigned int))objc_msgSend)(
        channel, @selector(setCurveValueWithDouble:atTime:options:), raw, time, 0);
    return nil;
}

static NSString *SpliceKit_writeEnum(id channel, id value, CMTime time) {
    NSArray *labels = SpliceKit_channelObject(channel, @selector(strings));
    NSNumber *chosen = SpliceKit_jsonNumber(value);
    NSString *label = SpliceKit_jsonString(value);
    if (!chosen && !label) return @"Expected an option label or number";
    BOOL known = !labels.count;
    for (NSUInteger i = 0; i < labels.count; i++) {
        NSNumber *candidate = SpliceKit_optionValue(channel, labels[i], i);
        if (chosen ? [candidate isEqual:chosen]
                   : [[labels[i] description] caseInsensitiveCompare:label] == NSOrderedSame) {
            chosen = candidate;
            known = YES;
            break;
        }
    }
    if (!chosen || !known) {
        return [NSString stringWithFormat:@"'%@' is not an option. Options: %@", value,
                [labels componentsJoinedByString:@", "]];
    }
    if ([channel isKindOfClass:objc_getClass("CHChannelDiscreteColor")]) {
        ((void (*)(id, SEL, int))objc_msgSend)(channel, @selector(setColorIndex:), chosen.intValue);
    } else {
        ((void (*)(id, SEL, int, CMTime, unsigned int))objc_msgSend)(
            channel, @selector(setCurveIntValue:atTime:options:), chosen.intValue, time, 0);
    }
    return nil;
}

static NSArray *SpliceKit_colorComponents(id value) {
    NSString *hex = SpliceKit_jsonString(value);
    if (hex) {
        hex = [hex stringByReplacingOccurrencesOfString:@"#" withString:@""];
        unsigned int rgb = 0;
        NSScanner *scanner = [NSScanner scannerWithString:hex];
        if ((hex.length != 6 && hex.length != 8) || ![scanner scanHexInt:&rgb] || !scanner.atEnd) return nil;
        NSMutableArray *parts = [NSMutableArray array];
        for (NSInteger shift = (NSInteger)hex.length * 4 - 8; shift >= 0; shift -= 8) {
            [parts addObject:@(((rgb >> shift) & 0xFF) / 255.0)];
        }
        return parts;
    }
    if (![value isKindOfClass:[NSArray class]] || ([value count] != 3 && [value count] != 4)) return nil;
    for (id part in value) if (!SpliceKit_jsonNumber(part)) return nil;
    return value;
}

static NSString *SpliceKit_writeColor(id channel, id value, CMTime time) {
    NSArray *parts = SpliceKit_colorComponents(value);
    if (!parts) return @"Expected \"#RRGGBB\", \"#RRGGBBAA\", or an array of 3 or 4 components from 0 to 1";
    double red = [parts[0] doubleValue], green = [parts[1] doubleValue], blue = [parts[2] doubleValue];
    if (![channel isKindOfClass:objc_getClass("CHChannelColor")]) {
        if (parts.count == 4) return @"This color has no alpha component";
        ((void (*)(id, SEL, CMTime, double, double, double, unsigned int))objc_msgSend)(
            channel, @selector(setColorAtTime:curveRed:curveGreen:curveBlue:options:), time, red, green, blue, 0);
        return nil;
    }
    double alpha = parts.count == 4 ? [parts[3] doubleValue]
        : ((double (*)(id, SEL, CMTime))objc_msgSend)(channel, @selector(alphaCurveValueAtTime:), time);
    ((void (*)(id, SEL, CMTime, double, double, double, double, unsigned int))objc_msgSend)(
        channel, @selector(setColorAtTime:curveRed:curveGreen:curveBlue:curveAlpha:options:),
        time, red, green, blue, alpha, 0);
    return nil;
}

static NSString *SpliceKit_writeCompound(id channel, id value, CMTime time) {
    NSArray *children = SpliceKit_channelChildren(channel);
    if ([value isKindOfClass:[NSArray class]]) {
        if ([value count] != children.count) {
            return [NSString stringWithFormat:@"Expected %lu components", (unsigned long)children.count];
        }
        NSUInteger index = 0;
        for (id child in children) {
            NSString *error = SpliceKit_writeChannel(child, value[index++], time);
            if (error) return error;
        }
        return nil;
    }
    if (![value isKindOfClass:[NSDictionary class]] || ![value count]) return @"Expected an array or an object of components";
    for (NSString *name in value) {
        id match = nil;
        for (id child in children) {
            NSString *childName = SpliceKit_channelObject(child, @selector(name)) ?: @"";
            if ([childName caseInsensitiveCompare:name] == NSOrderedSame) match = child;
        }
        if (!match) return [NSString stringWithFormat:@"This parameter has no component '%@'", name];
        NSString *error = SpliceKit_writeChannel(match, value[name], time);
        if (error) return error;
    }
    return nil;
}

NSString *SpliceKit_writeChannel(id channel, id value, CMTime time) {
    NSString *kind = SpliceKit_channelKind(channel);
    if (SpliceKit_channelIsLocked(channel)) return @"This parameter has no effect with the current settings";
    if ([@[@"bool", @"integer", @"number"] containsObject:kind]) {
        return SpliceKit_writeNumber(channel, kind, value, time);
    }
    if ([kind isEqualToString:@"enum"]) return SpliceKit_writeEnum(channel, value, time);
    if ([kind isEqualToString:@"color"]) return SpliceKit_writeColor(channel, value, time);
    if ([kind isEqualToString:@"compound"]) return SpliceKit_writeCompound(channel, value, time);
    if ([kind isEqualToString:@"data"]) return SpliceKit_writeData(channel, value, time);
    if ([kind isEqualToString:@"font"]) return SpliceKit_writeFont(channel, value);
    if ([kind isEqualToString:@"media"]) return SpliceKit_writeMedia(channel, value);
    if ([kind isEqualToString:@"text"]) {
        NSString *text = SpliceKit_jsonString(value);
        if (!text) return @"Expected text";
        ((void (*)(id, SEL, id))objc_msgSend)(channel, @selector(setString:), text);
        return nil;
    }
    if ([kind isEqualToString:@"button"]) return @"This parameter is a button. Press it instead of setting a value.";
    return [NSString stringWithFormat:@"A %@ parameter has no single value. Set the parameters inside it.", kind];
}

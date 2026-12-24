//
//  SpliceKitOTIOConversionTitles.m
//  Identifies title generators and writes title elements.
//

#import "SpliceKitInternal.h"

/// Return GeneratorReference parameters if present.
static NSDictionary *otio_generatorParams(NSDictionary *ref) {
    NSDictionary *params = [ref[@"parameters"] isKindOfClass:[NSDictionary class]] ? ref[@"parameters"] : nil;
    return params ?: @{};
}

/// Identify generator references that should roundtrip as FCP titles.
BOOL otio_isTitleGenerator(NSDictionary *ref) {
    NSString *schema = ref[@"OTIO_SCHEMA"] ?: @"";
    if (![schema hasPrefix:@"GeneratorReference."]) return NO;

    NSString *kind = ref[@"generator_kind"] ?: @"";
    if ([kind isEqualToString:@"Title"] ||
        [kind isEqualToString:@"title"] ||
        [kind isEqualToString:@"fcpx.title"]) {
        return YES;
    }

    NSDictionary *params = otio_generatorParams(ref);
    return params[@"text_xml"] != nil || params[@"text_style_def_xml"] != nil;
}

// ---- Main converter ----

/// Extract text from Premiere-style GeneratorReference clips.
/// Premiere stores title text as base64-encoded AE binary blobs.
static NSString *otio_extractPremiereText(NSDictionary *clip) {
    NSArray *effects = clip[@"effects"] ?: @[];
    for (NSDictionary *effect in effects) {
        NSDictionary *ppro = effect[@"metadata"][@"PremierePro_OTIO"] ?: @{};
        if (![ppro[@"MatchName"] isEqualToString:@"AE.ADBE Text"]) continue;
        for (NSDictionary *param in ppro[@"Parameters"] ?: @[]) {
            if (![param[@"DisplayName"] isEqualToString:@"Source Text"]) continue;
            id val = param[@"StartValue"];
            if ([val isKindOfClass:[NSDictionary class]]) val = val[@"Value"];
            if (![val isKindOfClass:[NSString class]]) continue;
            NSData *decoded = [[NSData alloc] initWithBase64EncodedString:(NSString *)val options:0];
            if (!decoded || decoded.length == 0) continue;
            // Scan for ASCII text fragments — the longest meaningful one is the title text
            const uint8_t *bytes = decoded.bytes;
            NSUInteger len = decoded.length;
            NSMutableArray *fragments = [NSMutableArray array];
            NSUInteger i = 0;
            while (i < len) {
                if (bytes[i] >= 0x20 && bytes[i] < 0x7f) {
                    NSUInteger start = i;
                    while (i < len && bytes[i] >= 0x20 && bytes[i] < 0x7f) i++;
                    NSString *seg = [[NSString alloc] initWithBytes:bytes + start
                                                             length:i - start
                                                           encoding:NSASCIIStringEncoding];
                    if (seg && seg.length >= 2) {
                        // Filter out known font names and binary metadata
                        NSArray *skipPrefixes = @[@"Adobe", @"Myriad", @"Mini", @"Kozuka",
                                                  @"Source", @"Times", @"Arial", @"Helvet"];
                        BOOL skip = NO;
                        for (NSString *prefix in skipPrefixes) {
                            if ([seg hasPrefix:prefix]) { skip = YES; break; }
                        }
                        if (!skip) [fragments addObject:seg];
                    }
                } else {
                    i++;
                }
            }
            // Return the last meaningful fragment (Premiere puts text near the end)
            return fragments.lastObject;
        }
    }
    return nil;
}

/// Build a <title> FCPXML element string from an OTIO GeneratorReference clip.
/// titleEffectRef is the resource ID for the Basic Title effect (e.g. "r4").
NSString *otio_buildTitleElement(NSDictionary *child, NSDictionary *ref,
                                        NSString *offsetStr, NSString *durationStr,
                                        int *tsCounter, NSString *titleEffectRef) {
    NSDictionary *genMeta = otio_fcpxMeta(ref);
    NSDictionary *params = otio_generatorParams(ref);
    NSString *clipName = otio_esc(child[@"name"] ?: @"Title");

    // Get text content: FCPXML metadata > Premiere extraction > clip name
    NSString *text = genMeta[@"text"] ?: params[@"text"];
    if (!text || text.length == 0) {
        text = otio_extractPremiereText(child);
    }
    if (!text || text.length == 0) {
        text = child[@"name"] ?: @"Title";
    }

    NSMutableString *xml = [NSMutableString string];

    // Build text-style-def and text body
    NSArray *paramXml = [params[@"param_xml"] isKindOfClass:[NSArray class]] ? params[@"param_xml"] : nil;
    NSArray *rawTextXml = [params[@"text_xml"] isKindOfClass:[NSArray class]] ? params[@"text_xml"] : nil;
    NSArray *rawStyleDefs = [params[@"text_style_def_xml"] isKindOfClass:[NSArray class]] ? params[@"text_style_def_xml"] : nil;
    NSArray *textSegments = genMeta[@"text_segments"];
    NSArray *styleDefs = genMeta[@"text_style_defs"];

    NSString *tsId = [NSString stringWithFormat:@"ts%d", (*tsCounter)++];

    // Use round-tripped ref or fall back to Basic Title effect
    NSString *effectRef = genMeta[@"ref"] ?: titleEffectRef;
    [xml appendFormat:@"<title name=\"%@\" ref=\"%@\" offset=\"%@\" duration=\"%@\" start=\"3600s\"",
        clipName, effectRef, offsetStr, durationStr];

    // Add role if present
    NSString *role = genMeta[@"role"] ?: params[@"role"];
    if (role) [xml appendFormat:@" role=\"%@\"", otio_esc(role)];
    [xml appendString:@">\n"];

    // Motion/title parameters must precede text blocks.
    if (paramXml && paramXml.count > 0) {
        for (NSString *raw in paramXml) {
            if (![raw isKindOfClass:[NSString class]] || raw.length == 0) continue;
            [xml appendFormat:@"                            %@\n", raw];
        }
    }

    // Text content
    if (rawTextXml && rawTextXml.count > 0) {
        for (NSString *raw in rawTextXml) {
            if (![raw isKindOfClass:[NSString class]] || raw.length == 0) continue;
            [xml appendFormat:@"                            %@\n", raw];
        }
    } else if (textSegments && [textSegments isKindOfClass:[NSArray class]] && textSegments.count > 0) {
        [xml appendString:@"                            <text>"];
        for (NSDictionary *seg in textSegments) {
            NSString *segRef = seg[@"ref"] ?: @"";
            NSString *segText = seg[@"text"] ?: @"";
            [xml appendFormat:@"<text-style ref=\"%@\">%@</text-style>",
                otio_esc(segRef), otio_esc(segText)];
        }
        [xml appendString:@"</text>\n"];
    } else {
        [xml appendFormat:@"                            <text><text-style ref=\"%@\">%@</text-style></text>\n",
            tsId, otio_esc(text)];
    }

    // Text style definitions
    if (rawStyleDefs && rawStyleDefs.count > 0) {
        for (NSString *raw in rawStyleDefs) {
            if (![raw isKindOfClass:[NSString class]] || raw.length == 0) continue;
            [xml appendFormat:@"                            %@\n", raw];
        }
    } else if (styleDefs && [styleDefs isKindOfClass:[NSArray class]] && styleDefs.count > 0) {
        for (NSDictionary *sd in styleDefs) {
            NSString *sdId = sd[@"id"] ?: tsId;
            NSDictionary *attrs = sd[@"attrs"] ?: @{};
            NSMutableString *attrStr = [NSMutableString string];
            for (NSString *key in attrs) {
                [attrStr appendFormat:@" %@=\"%@\"", key, otio_esc(attrs[key])];
            }
            [xml appendFormat:@"                            <text-style-def id=\"%@\">"
                @"<text-style%@/></text-style-def>\n", otio_esc(sdId), attrStr];
        }
    } else {
        // Default style — matches FCP's own Basic Title output
        [xml appendFormat:@"                            <text-style-def id=\"%@\">"
            @"<text-style font=\"Helvetica\" fontSize=\"63\" fontFace=\"Regular\" fontColor=\"1 1 1 1\" alignment=\"center\"/>"
            @"</text-style-def>\n", tsId];
    }

    // Restore adjust-transform if present
    NSDictionary *adjTransform = genMeta[@"adjust_transform"];
    if (adjTransform && [adjTransform isKindOfClass:[NSDictionary class]]) {
        NSMutableString *attrStr = [NSMutableString string];
        for (NSString *key in adjTransform) {
            [attrStr appendFormat:@" %@=\"%@\"", key, otio_esc(adjTransform[key])];
        }
        [xml appendFormat:@"                            <adjust-transform%@/>\n", attrStr];
    }

    [xml appendString:@"                        </title>"];
    return xml;
}

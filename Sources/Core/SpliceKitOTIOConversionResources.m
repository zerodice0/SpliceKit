//
//  SpliceKitOTIOConversionResources.m
//  Reads FCPXML round-trip metadata and collects asset and effect resources.
//

#import "SpliceKitInternal.h"

/// Normalize OTIO media references to valid FCPXML URLs.
/// Some producers write absolute POSIX paths into target_url even though FCPXML
/// expects URL strings. FCP can silently drop clips when these are not encoded.
static NSString *otio_mediaSrcURL(NSString *targetURL) {
    if (!targetURL || targetURL.length == 0) return @"";
    if ([targetURL containsString:@"://"]) return targetURL;
    if ([targetURL hasPrefix:@"/"]) {
        return [NSURL fileURLWithPath:targetURL].absoluteString;
    }
    return targetURL;
}

/// Return FCPXML-specific metadata using either the modern upstream key ("fcpx")
/// or the older contrib adapter namespace ("fcpx_xml").
NSDictionary *otio_fcpxMeta(NSDictionary *obj) {
    NSDictionary *metadata = [obj[@"metadata"] isKindOfClass:[NSDictionary class]] ? obj[@"metadata"] : @{};
    NSDictionary *fcpx = [metadata[@"fcpx"] isKindOfClass:[NSDictionary class]] ? metadata[@"fcpx"] : nil;
    if (fcpx) return fcpx;
    NSDictionary *fcpxXml = [metadata[@"fcpx_xml"] isKindOfClass:[NSDictionary class]] ? metadata[@"fcpx_xml"] : nil;
    return fcpxXml ?: @{};
}

NSDictionary *otio_dict(id value) {
    return [value isKindOfClass:[NSDictionary class]] ? value : nil;
}

static NSArray *otio_array(id value) {
    return [value isKindOfClass:[NSArray class]] ? value : nil;
}

static NSString *otio_string(id value) {
    if (!value || value == (id)kCFNull) return nil;
    return [value isKindOfClass:[NSString class]] ? value : [value description];
}

/// Read values from both SpliceKit's older flat metadata and PR #7's
/// structured metadata shape, e.g. fcpx.asset.attrs.uid or fcpx.effect.resource.uid.
static id otio_fcpxNestedValue(NSDictionary *meta, NSString *section, NSString *key) {
    id flat = meta[key];
    if (flat) return flat;
    NSDictionary *sectionDict = otio_dict(meta[section]);
    id sectionValue = sectionDict[key];
    if (sectionValue) return sectionValue;
    NSDictionary *attrs = otio_dict(sectionDict[@"attrs"]);
    id attrValue = attrs[key];
    if (attrValue) return attrValue;
    NSDictionary *resource = otio_dict(sectionDict[@"resource"]);
    return resource[key];
}

static NSString *otio_fcpxAssetValue(NSDictionary *meta, NSString *key) {
    return otio_string(otio_fcpxNestedValue(meta, @"asset", key));
}

static NSArray *otio_fcpxAssetMediaReps(NSDictionary *meta) {
    NSArray *mediaReps = otio_array(meta[@"media_reps"]);
    if (mediaReps) return mediaReps;
    NSDictionary *asset = otio_dict(meta[@"asset"]);
    return otio_array(asset[@"media_reps"]) ?: @[];
}

NSString *otio_fcpxEffectRef(NSDictionary *meta) {
    return otio_string(
        meta[@"ref"] ?:
        otio_dict(meta[@"attrs"])[@"ref"] ?:
        otio_dict(meta[@"resource"])[@"id"] ?:
        otio_fcpxNestedValue(meta, @"effect", @"ref")
    );
}

static NSString *otio_fcpxEffectUID(NSDictionary *meta) {
    return otio_string(
        meta[@"uid"] ?:
        otio_dict(meta[@"resource"])[@"uid"] ?:
        otio_fcpxNestedValue(meta, @"effect", @"uid")
    );
}

NSString *otio_fcpxEffectName(NSDictionary *effect, NSDictionary *meta) {
    return otio_string(
        effect[@"effect_name"] ?:
        effect[@"name"] ?:
        meta[@"name"] ?:
        otio_dict(meta[@"resource"])[@"name"] ?:
        otio_fcpxNestedValue(meta, @"effect", @"name")
    ) ?: @"";
}

NSString *otio_fcpxEffectElement(NSDictionary *meta) {
    return otio_string(meta[@"element"] ?: meta[@"type"] ?: otio_fcpxNestedValue(meta, @"effect", @"element"));
}

id otio_fcpxEffectParams(NSDictionary *meta) {
    return meta[@"params"] ?: otio_fcpxNestedValue(meta, @"effect", @"params");
}

void otio_appendParams(NSMutableString *xml, id params, NSString *indent) {
    if ([params isKindOfClass:[NSDictionary class]]) {
        for (NSString *pName in (NSDictionary *)params) {
            [xml appendFormat:@"%@<param name=\"%@\" value=\"%@\"/>",
                indent, otio_esc(pName), otio_esc([(NSDictionary *)params objectForKey:pName])];
        }
        return;
    }

    if (![params isKindOfClass:[NSArray class]]) return;
    for (NSDictionary *param in (NSArray *)params) {
        if (![param isKindOfClass:[NSDictionary class]]) continue;
        NSMutableString *attrs = [NSMutableString string];
        for (NSString *key in param) {
            id val = param[key];
            if (!val || val == (id)kCFNull) continue;
            [attrs appendFormat:@" %@=\"%@\"", key, otio_esc(val)];
        }
        if (attrs.length > 0) {
            [xml appendFormat:@"%@<param%@/>", indent, attrs];
        }
    }
}

void otio_collectResources(NSArray *tracks, NSMutableDictionary *assets, NSMutableString *assetXml,
    NSMutableDictionary *effectRefs, NSMutableString *effectXml) {
    int resCounter = 5; // r1=format, r2=cross dissolve, r3=audio crossfade, r4=basic title

    for (NSDictionary *t in tracks) {
        for (NSDictionary *c in t[@"children"] ?: @[]) {
            if (![c[@"OTIO_SCHEMA"] hasPrefix:@"Clip."]) continue;
            NSDictionary *ref = otio_mediaRef(c);
            if (!otio_isExternal(ref)) continue;
            NSString *url = ref[@"target_url"];
            if (assets[url]) continue;

            NSString *aid = [NSString stringWithFormat:@"r%d", resCounter++];
            assets[url] = aid;

            // Duration from available_range or source_range
            NSDictionary *durRT = ref[@"available_range"] ? ref[@"available_range"][@"duration"] : c[@"source_range"][@"duration"];
            NSString *durStr = otio_time(durRT);

            // hasVideo/hasAudio: check track kind
            NSString *kind = t[@"kind"] ?: @"Video";
            BOOL isVideo = [kind isEqualToString:@"Video"];

            // Preserve asset metadata from FCPXML round-trip (uid, audioChannels, etc.)
            NSDictionary *refMeta = otio_fcpxMeta(ref);
            NSMutableString *assetAttrs = [NSMutableString stringWithFormat:
                @"        <asset name=\"%@\" format=\"r1\" id=\"%@\" duration=\"%@\" start=\"0s\" hasVideo=\"%d\" hasAudio=\"1\"",
                otio_esc(c[@"name"] ?: @"Clip"), aid, durStr, isVideo ? 1 : 0];
            // Optional metadata attributes
            for (NSString *metaKey in @[@"uid", @"audioSources", @"audioChannels",
                                        @"audioRate", @"videoSources"]) {
                id val = otio_fcpxAssetValue(refMeta, metaKey);
                if (val) [assetAttrs appendFormat:@" %@=\"%@\"", metaKey, val];
            }
            [assetAttrs appendString:@">\n"];
            [assetXml appendString:assetAttrs];

            // Preserve media-rep attributes from FCPXML adapter PR #7 metadata.
            // Fall back to target_url when the OTIO came from another producer.
            NSString *uidVal = otio_fcpxAssetValue(refMeta, @"uid");
            NSString *srcURL = otio_mediaSrcURL(url);
            NSDictionary *mediaRep = nil;
            for (NSDictionary *rep in otio_fcpxAssetMediaReps(refMeta)) {
                if (![rep isKindOfClass:[NSDictionary class]]) continue;
                if (!mediaRep || [rep[@"kind"] isEqualToString:@"original-media"]) {
                    mediaRep = rep;
                }
                if ([rep[@"kind"] isEqualToString:@"original-media"]) break;
            }
            if (mediaRep) {
                NSMutableString *repAttrs = [NSMutableString string];
                NSMutableSet *seenRepKeys = [NSMutableSet set];
                for (NSString *key in mediaRep) {
                    id val = mediaRep[key];
                    if (!val || val == (id)kCFNull) continue;
                    [seenRepKeys addObject:key];
                    [repAttrs appendFormat:@" %@=\"%@\"", key, otio_esc(val)];
                }
                if (![seenRepKeys containsObject:@"src"]) {
                    [repAttrs appendFormat:@" src=\"%@\"", otio_esc(srcURL)];
                }
                if (uidVal.length > 0 && ![seenRepKeys containsObject:@"sig"]) {
                    [repAttrs appendFormat:@" sig=\"%@\"", otio_esc(uidVal)];
                }
                [assetXml appendFormat:@"            <media-rep%@/>\n        </asset>\n", repAttrs];
            } else if (uidVal && uidVal.length > 0) {
                [assetXml appendFormat:
                    @"            <media-rep kind=\"original-media\" sig=\"%@\" src=\"%@\"/>\n"
                    @"        </asset>\n", otio_esc(uidVal), otio_esc(srcURL)];
            } else {
                [assetXml appendFormat:
                    @"            <media-rep kind=\"original-media\" src=\"%@\"/>\n"
                    @"        </asset>\n", otio_esc(srcURL)];
            }

            // Collect effect resources from clip effects
            for (NSDictionary *eff in c[@"effects"] ?: @[]) {
                NSDictionary *fcpxMeta = otio_fcpxMeta(eff);
                NSString *eRef = otio_fcpxEffectRef(fcpxMeta);
                NSString *eName = otio_fcpxEffectName(eff, fcpxMeta);
                // Skip adjust-* (not effect resources) and empty refs
                if (!eRef || eRef.length == 0) continue;
                if ([eName hasPrefix:@"adjust-"]) continue;
                if (effectRefs[eRef]) continue;
                NSString *eid = [NSString stringWithFormat:@"r%d", resCounter++];
                effectRefs[eRef] = eid;
                NSString *uid = otio_fcpxEffectUID(fcpxMeta) ?: @"";
                if (uid.length > 0) {
                    [effectXml appendFormat:
                        @"        <effect id=\"%@\" name=\"%@\" uid=\"%@\"/>\n",
                        eid, otio_esc(eName), otio_esc(uid)];
                } else {
                    [effectXml appendFormat:
                        @"        <effect id=\"%@\" name=\"%@\"/>\n",
                        eid, otio_esc(eName)];
                }
            }
        }
    }
}

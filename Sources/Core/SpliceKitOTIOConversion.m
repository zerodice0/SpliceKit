//
//  SpliceKitOTIOConversion.m
//  Reads OpenTimelineIO timelines and assembles FCPXML projects.
//

#import "SpliceKitInternal.h"
#import <limits.h>
#import <math.h>

#pragma mark - OpenTimelineIO Native Conversion

// ---- OTIO → FCPXML helpers ----
NSString *otio_esc(id value) {
    if (!value || value == (id)kCFNull) return @"";
    NSString *str = [value isKindOfClass:[NSString class]] ? value : [value description];
    NSMutableString *s = [str mutableCopy];
    [s replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, s.length)];
    return s;
}

static long long otio_gcd(long long a, long long b) {
    a = llabs(a); b = llabs(b);
    while (b) { long long t = b; b = a % b; a = t; }
    return a ?: 1;
}

/// Convert OTIO RationalTime dict {value, rate} to FCPXML time string (e.g. "385385/24000s").
/// Uses canonical SMPTE timebases to keep frame-exact alignment.
NSString *otio_time(NSDictionary *rt) {
    if (!rt) return @"0s";
    double val = [rt[@"value"] doubleValue];
    double rate = [rt[@"rate"] doubleValue];
    if (rate <= 0 || val == 0) return @"0s";
    // The numerator is scaled by up to 1001 before it is written.
    if (!isfinite(val) || !isfinite(rate) || fabs(val) > LLONG_MAX / 1024 || rate > LLONG_MAX / 1024) {
        [NSException raise:NSInvalidArgumentException format:@"OTIO rational time out of range"];
    }

    // Map known SMPTE rates to canonical numerator multiplier and denominator.
    // OTIO stores frame counts at the clip rate. FCPXML needs rational seconds
    // aligned to the sequence timebase so every time lands on a frame boundary.
    // For 23.976fps: value * 1001 / 24000 = exact seconds
    //
    // IMPORTANT: Do NOT GCD-simplify for known rates. FCP requires the canonical
    // denominator (e.g. 24000) — simplified fractions like 1001/800 (= 30030/24000)
    // cause "unexpected value" errors even though they're mathematically equal.
    long long frameVal = (long long)round(val);
    long long num, den;
    BOOL canonical = NO;

    if (fabs(rate - 24000.0/1001.0) < 0.01) {       // 23.976
        num = frameVal * 1001; den = 24000; canonical = YES;
    } else if (fabs(rate - 24.0) < 0.01) {
        num = frameVal * 100;  den = 2400;  canonical = YES;
    } else if (fabs(rate - 25.0) < 0.01) {
        num = frameVal * 100;  den = 2500;  canonical = YES;
    } else if (fabs(rate - 30000.0/1001.0) < 0.01) { // 29.97
        num = frameVal * 1001; den = 30000; canonical = YES;
    } else if (fabs(rate - 30.0) < 0.01) {
        num = frameVal * 100;  den = 3000;  canonical = YES;
    } else if (fabs(rate - 50.0) < 0.01) {
        num = frameVal * 100;  den = 5000;  canonical = YES;
    } else if (fabs(rate - 60000.0/1001.0) < 0.01) { // 59.94
        num = frameVal * 1001; den = 60000; canonical = YES;
    } else if (fabs(rate - 60.0) < 0.01) {
        num = frameVal * 100;  den = 6000;  canonical = YES;
    } else {
        // Unknown rate — GCD-simplify
        num = (long long)round(val * 1000.0);
        den = (long long)round(rate * 1000.0);
    }

    if (!canonical) {
        long long g = otio_gcd(num, den);
        num /= g; den /= g;
    }
    if (num == 0 || den == 0) return @"0s";
    if (den == 1) return [NSString stringWithFormat:@"%llds", num];
    return [NSString stringWithFormat:@"%lld/%llds", num, den];
}

/// Get the media reference from an OTIO Clip dict.
NSDictionary *otio_mediaRef(NSDictionary *clip) {
    NSDictionary *refs = otio_dict(clip[@"media_references"]);
    id key = clip[@"active_media_reference_key"];
    if (![key isKindOfClass:[NSString class]]) key = @"DEFAULT_MEDIA";
    return otio_dict(refs[key]) ?: otio_dict(clip[@"media_reference"]);
}

/// Check if a media reference is a usable external file.
BOOL otio_isExternal(NSDictionary *ref) {
    id schema = ref[@"OTIO_SCHEMA"];
    return [schema isKindOfClass:[NSString class]] && [schema hasPrefix:@"ExternalReference."] &&
        [ref[@"target_url"] isKindOfClass:[NSString class]];
}

// Optional OTIO fields are serialized as null; the converter expects absent keys.
static void otio_removeNulls(id value) {
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *dict = value;
        NSMutableArray *nullKeys = nil;
        for (id key in dict) {
            id child = dict[key];
            if (child == (id)kCFNull) {
                if (!nullKeys) nullKeys = [NSMutableArray array];
                [nullKeys addObject:key];
            } else {
                otio_removeNulls(child);
            }
        }
        if (nullKeys) [dict removeObjectsForKeys:nullKeys];
    } else if ([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *array = value;
        NSUInteger count = array.count;
        NSUInteger retained = 0;
        for (NSUInteger i = 0; i < count; i++) {
            id child = array[i];
            if (child == (id)kCFNull) continue;
            otio_removeNulls(child);
            if (retained != i) array[retained] = child;
            ++retained;
        }
        if (retained != count) [array removeObjectsInRange:NSMakeRange(retained, count - retained)];
    }
}

static NSString *otio_convertTimeline(NSDictionary *root, NSString *otioPath) {
    NSString *projectName = root[@"name"] ?: @"";
    if (![projectName isKindOfClass:[NSString class]] || projectName.length == 0) {
        projectName = otioPath.lastPathComponent.stringByDeletingPathExtension ?: @"Imported";
    }
    NSDictionary *stack = otio_dict(root[@"tracks"]);
    if (!stack) return nil;
    id children = stack[@"children"];
    if (children && ![children isKindOfClass:[NSArray class]]) return nil;
    NSArray *tracks = children ?: @[];

    // Resolution from metadata (Premiere stores it in PremierePro_OTIO)
    NSDictionary *stackMeta = otio_dict(stack[@"metadata"]);
    NSDictionary *pMeta = stackMeta[@"PremierePro_OTIO"] ?: @{};
    int width = [pMeta[@"VideoResolution"][@"width"] intValue] ?: 1920;
    int height = [pMeta[@"VideoResolution"][@"height"] intValue] ?: 1080;

    // Separate video/audio tracks
    NSMutableArray *videoTracks = [NSMutableArray array];
    NSMutableArray *audioTracks = [NSMutableArray array];
    for (NSDictionary *t in tracks) {
        if ([t[@"kind"] isEqualToString:@"Audio"]) [audioTracks addObject:t];
        else [videoTracks addObject:t];
    }

    // Detect fps from first video clip
    double fps = 24.0;
    for (NSDictionary *t in videoTracks) {
        for (NSDictionary *c in t[@"children"] ?: @[]) {
            double r = [c[@"source_range"][@"duration"][@"rate"] doubleValue];
            if (r > 1) { fps = r; goto found; }
        }
    }
    found:;

    // FCP format name + frame duration
    NSString *fmtName, *frameDur;
    struct { double lo, hi; const char *name; const char *dur; } fmts[] = {
        {23.9, 24.0, "2398", "1001/24000s"}, {24.0, 24.1, "24", "100/2400s"},
        {24.9, 25.1, "25", "100/2500s"}, {29.9, 30.0, "2997", "1001/30000s"},
        {30.0, 30.1, "30", "100/3000s"}, {49.9, 50.1, "50", "100/5000s"},
        {59.9, 60.0, "5994", "1001/60000s"}, {60.0, 60.1, "60", "100/6000s"},
    };
    if (!isfinite(fps) || fps > INT_MAX / 100) return nil;
    fmtName = [NSString stringWithFormat:@"FFVideoFormat%dp%d", height, (int)round(fps)];
    frameDur = [NSString stringWithFormat:@"100/%ds", (int)round(fps * 100)];
    for (int i = 0; i < 8; i++) {
        if (fps >= fmts[i].lo && fps < fmts[i].hi) {
            fmtName = [NSString stringWithFormat:@"FFVideoFormat%dp%s", height, fmts[i].name];
            frameDur = @(fmts[i].dur);
            break;
        }
    }

    // ---- Effect resources ----
    // Standard FCP effect IDs (stable across all installations).
    // r2 = Cross Dissolve, r3 = Audio Crossfade, r4 = Basic Title
    NSString *crossDissolveEffectId = @"r2";
    NSString *audioCrossfadeEffectId = @"r3";
    NSString *basicTitleEffectId = @"r4";

    // ---- Collect unique assets ----
    NSMutableDictionary *assets = [NSMutableDictionary dictionary]; // targetUrl → assetId
    NSMutableString *assetXml = [NSMutableString string];
    NSMutableDictionary *effectRefs = [NSMutableDictionary dictionary]; // effectRef → effectId
    NSMutableString *effectXml = [NSMutableString string];
    otio_collectResources(tracks, assets, assetXml, effectRefs, effectXml);

    // ---- Build spine items array from primary video track ----
    // Accumulate frame counts (not seconds) to preserve frame-exact alignment.
    NSDictionary *primaryTrack = videoTracks.firstObject;
    NSMutableArray *spineItems = [NSMutableArray array];
    const OTIOEffectIDs effects = {crossDissolveEffectId, audioCrossfadeEffectId, basicTitleEffectId};
    double runFrames = otio_buildPrimarySpine(primaryTrack, spineItems, fps, assets, effectRefs, &effects);
    otio_attachConnectedClips(videoTracks, audioTracks, spineItems, fps, assets, basicTitleEffectId);

    // ---- Assemble FCPXML ----
    // runFrames is total frames accumulated from the primary track
    double totalRate = fps;
    // Find the rate from the primary track's first clip for consistency
    for (NSDictionary *child in primaryTrack[@"children"] ?: @[]) {
        double r = [child[@"source_range"][@"duration"][@"rate"] doubleValue];
        if (r > 0) { totalRate = r; break; }
    }
    NSDictionary *seqDurRT = @{@"value": @(runFrames), @"rate": @(totalRate)};
    NSMutableString *xml = [NSMutableString string];
    [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE fcpxml>\n"];
    [xml appendFormat:@"<fcpxml version=\"1.14\">\n    <resources>\n"];
    [xml appendFormat:@"        <format id=\"r1\" frameDuration=\"%@\" width=\"%d\" height=\"%d\" name=\"%@\"/>\n",
        frameDur, width, height, fmtName];
    [xml appendFormat:@"        <effect id=\"%@\" name=\"Cross Dissolve\" uid=\"FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265\"/>\n", crossDissolveEffectId];
    [xml appendFormat:@"        <effect id=\"%@\" name=\"Audio Crossfade\" uid=\"FFAudioTransition\"/>\n", audioCrossfadeEffectId];
    [xml appendFormat:@"        <effect id=\"%@\" name=\"Basic Title\" uid=\".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti\"/>\n", basicTitleEffectId];
    [xml appendString:effectXml]; // clip effect resources
    [xml appendString:assetXml];
    [xml appendString:@"    </resources>\n"];
    [xml appendFormat:@"    <event name=\"%@\">\n", otio_esc(projectName)];

    // Asset-clip browser items (so clips appear in FCP's event browser)
    for (NSString *url in assets) {
        NSString *aid = assets[url];
        // Find the clip to get its name and duration
        for (NSDictionary *t in tracks) {
            for (NSDictionary *c in t[@"children"] ?: @[]) {
                NSDictionary *cRef = otio_mediaRef(c);
                if (cRef && [cRef[@"target_url"] isEqualToString:url]) {
                    NSDictionary *durRT = cRef[@"available_range"] ?
                        cRef[@"available_range"][@"duration"] : c[@"source_range"][@"duration"];
                    [xml appendFormat:
                        @"        <asset-clip name=\"%@\" ref=\"%@\" format=\"r1\" duration=\"%@\"/>\n",
                        otio_esc(c[@"name"] ?: @"Clip"), aid, otio_time(durRT)];
                    goto nextAsset;
                }
            }
        }
        nextAsset:;
    }

    [xml appendFormat:@"        <project name=\"%@\">\n", otio_esc(projectName)];
    [xml appendFormat:@"            <sequence format=\"r1\" duration=\"%@\" tcStart=\"0s\" tcFormat=\"NDF\">\n",
        otio_time(seqDurRT)];
    [xml appendString:@"                <spine>\n"];

    for (NSDictionary *si in spineItems) {
        NSString *type = si[@"type"];
        NSString *openTag = si[@"openTag"];
        NSString *childXml = si[@"childXml"];

        if ([type isEqualToString:@"transition"] || [type isEqualToString:@"title"]) {
            // Transitions and titles are self-contained elements (already have closing tags)
            [xml appendFormat:@"                    %@\n", openTag];
        } else {
            BOOL hasChildren = childXml.length > 0;
            if (hasChildren) {
                [xml appendFormat:@"                    %@%@\n", openTag, childXml];
                // Close tag: determine element name from opening tag
                NSString *closeTag = [openTag hasPrefix:@"<asset-clip"] ? @"</asset-clip>" :
                                     [openTag hasPrefix:@"<gap"] ? @"</gap>" : @"</clip>";
                [xml appendFormat:@"                    %@\n", closeTag];
            } else {
                // Self-close
                NSString *selfClose = [openTag stringByReplacingOccurrencesOfString:@">" withString:@"/>"
                    options:NSBackwardsSearch range:NSMakeRange(openTag.length - 1, 1)];
                [xml appendFormat:@"                    %@\n", selfClose];
            }
        }
    }

    [xml appendString:@"                </spine>\n"];
    [xml appendString:@"            </sequence>\n"];
    [xml appendString:@"        </project>\n"];
    [xml appendString:@"    </event>\n"];
    [xml appendString:@"</fcpxml>\n"];

    SpliceKit_log(@"[OTIO] Converted %@ → FCPXML (%lu bytes, %lu spine items, %lu assets)",
        otioPath.lastPathComponent, (unsigned long)xml.length,
        (unsigned long)spineItems.count, (unsigned long)assets.count);
    return xml;
}

NSString *SpliceKit_otioToFCPXML(NSString *otioPath) {
    @try {
        NSData *data = [NSData dataWithContentsOfFile:otioPath];
        if (!data) { SpliceKit_log(@"[OTIO] Could not read: %@", otioPath); return nil; }

        NSError *error = nil;
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:&error];
        if (!parsed) { SpliceKit_log(@"[OTIO] JSON error: %@", error); return nil; }

        NSDictionary *root = otio_dict(parsed);
        id schema = root[@"OTIO_SCHEMA"];
        if (![schema isKindOfClass:[NSString class]] || ![schema hasPrefix:@"Timeline."]) {
            SpliceKit_log(@"[OTIO] Not a Timeline");
            return nil;
        }
        otio_removeNulls(root);
        return otio_convertTimeline(root, otioPath);
    } @catch (NSException *exception) {
        SpliceKit_log(@"[OTIO] Conversion failed: %@", exception.reason);
        return nil;
    }
}

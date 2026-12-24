//
//  SpliceKitOTIOConversionSpine.m
//  Builds primary spine items and attaches connected video and audio clips.
//

#import "SpliceKitInternal.h"

/// Convert OTIO RationalTime to seconds.
static double otio_sec(NSDictionary *rt) {
    if (!rt) return 0;
    double val = [rt[@"value"] doubleValue];
    double rate = [rt[@"rate"] doubleValue];
    return (rate > 0) ? val / rate : 0;
}

/// Compute clip source start relative to asset start=0.
/// Returns the in-point in seconds for the start= attribute.
static double otio_sourceStart(NSDictionary *clip) {
    NSDictionary *sr = clip[@"source_range"];
    NSDictionary *ref = otio_mediaRef(clip);
    double srStart = otio_sec(sr[@"start_time"]);
    if (ref && ref[@"available_range"]) {
        double arStart = otio_sec(ref[@"available_range"][@"start_time"]);
        return srStart - arStart;
    }
    // No available_range → use 0 (safer than absolute Premiere timecodes)
    if (!otio_isExternal(ref)) return 0;
    return srStart;
}

double otio_buildPrimarySpine(NSDictionary *primaryTrack, NSMutableArray *spineItems,
    double fps, NSDictionary *assets, NSDictionary *effectRefs, const OTIOEffectIDs *effects) {
    // Helper: build an offset RationalTime dict from accumulated frames
    // Uses the primary track's rate for all offsets so they align to the sequence timebase.
    double (^frameVal)(NSDictionary *) = ^double(NSDictionary *rt) {
        return rt ? [rt[@"value"] doubleValue] : 0;
    };
    double (^frameRate)(NSDictionary *) = ^double(NSDictionary *rt) {
        double r = rt ? [rt[@"rate"] doubleValue] : 0;
        return r > 0 ? r : fps;
    };

    double runFrames = 0; // accumulated offset in frames at primary track rate

    // Pre-scan: for each clip, determine how many frames are eaten by
    // adjacent transitions (in_offset from following transition, out_offset from preceding).
    NSArray *primaryChildren = primaryTrack[@"children"] ?: @[];
    NSInteger pCount = primaryChildren.count;

    for (NSInteger ci = 0; ci < pCount; ci++) {
        NSDictionary *child = primaryChildren[ci];
        NSString *schema = child[@"OTIO_SCHEMA"] ?: @"";
        NSDictionary *srDur = child[@"source_range"][@"duration"];
        double durFrames = frameVal(srDur);
        double rate = frameRate(srDur);
        double durSec = (rate > 0) ? durFrames / rate : 0;

        // All time strings use the clip's native RationalTime directly
        // (no seconds→frames round-trip). For offsets, build from accumulated frames.
        NSDictionary *offRT = @{@"value": @(runFrames), @"rate": @(rate)};

        NSMutableDictionary *item = [NSMutableDictionary dictionary];
        item[@"timelineStartSec"] = @(runFrames / rate);
        item[@"timelineDurSec"] = @(durSec);
        item[@"rate"] = @(rate);
        item[@"childXml"] = [NSMutableString string];

        if ([schema hasPrefix:@"Transition."]) {
            NSDictionary *inRT = child[@"in_offset"];
            NSDictionary *outRT = child[@"out_offset"];
            double inFrames = frameVal(inRT);
            double outFrames = frameVal(outRT);
            double totalFrames = inFrames + outFrames;
            double tRate = frameRate(inRT);
            NSDictionary *durRT = @{@"value": @(totalFrames), @"rate": @(tRate)};
            NSDictionary *transOffRT = @{@"value": @(runFrames - inFrames), @"rate": @(tRate)};

            item[@"type"] = @"transition";
            if (inFrames == 0 && outFrames > 0) {
                // Fade-in from black (no effect reference needed)
                item[@"openTag"] = [NSString stringWithFormat:
                    @"<transition offset=\"%@\" duration=\"%@\">\n"
                    @"                        <filter-video ref=\"%@\" enabled=\"0\"/>\n"
                    @"                    </transition>",
                    otio_time(transOffRT), otio_time(durRT), effects->crossDissolveEffectId];
            } else if (inFrames > 0 && outFrames == 0) {
                // Fade-out to black
                item[@"openTag"] = [NSString stringWithFormat:
                    @"<transition offset=\"%@\" duration=\"%@\">\n"
                    @"                        <filter-video ref=\"%@\" enabled=\"0\"/>\n"
                    @"                    </transition>",
                    otio_time(transOffRT), otio_time(durRT), effects->crossDissolveEffectId];
            } else {
                // Cross dissolve — needs effect references
                item[@"openTag"] = [NSString stringWithFormat:
                    @"<transition name=\"Cross Dissolve\" offset=\"%@\" duration=\"%@\">\n"
                    @"                        <filter-video ref=\"%@\" name=\"Cross Dissolve\"/>\n"
                    @"                        <filter-audio ref=\"%@\" name=\"Audio Crossfade\"/>\n"
                    @"                    </transition>",
                    otio_time(transOffRT), otio_time(durRT),
                    effects->crossDissolveEffectId, effects->audioCrossfadeEffectId];
            }
            // Transitions overlap — do NOT advance runFrames
        } else if ([schema hasPrefix:@"Gap."]) {
            item[@"type"] = @"gap";
            item[@"sourceStartSec"] = @(3600.0);
            item[@"openTag"] = [NSString stringWithFormat:
                @"<gap name=\"Gap\" offset=\"%@\" duration=\"%@\" start=\"3600s\">",
                otio_time(offRT), otio_time(srDur)];
            runFrames += durFrames;
        } else if ([schema hasPrefix:@"Clip."]) {
            NSDictionary *ref = otio_mediaRef(child);
            NSString *refSchema = ref[@"OTIO_SCHEMA"] ?: @"";
            if (otio_isTitleGenerator(ref)) {
                // Title generator clip — build <title> element
                static int tsCounter = 1;
                NSString *titleXml = otio_buildTitleElement(child, ref,
                    otio_time(offRT), otio_time(srDur), &tsCounter, effects->basicTitleEffectId);
                item[@"type"] = @"title";
                item[@"sourceStartSec"] = @(3600.0);
                item[@"openTag"] = titleXml;
                runFrames += durFrames;
                goto clipDone;
            } else if ([refSchema hasPrefix:@"GeneratorReference."]) {
                // Non-title generators do not map cleanly to FCPXML in this path.
                item[@"type"] = @"gap";
                item[@"sourceStartSec"] = @(3600.0);
                item[@"openTag"] = [NSString stringWithFormat:
                    @"<gap name=\"%@\" offset=\"%@\" duration=\"%@\" start=\"3600s\">",
                    otio_esc(child[@"name"] ?: @"Gap"), otio_time(offRT), otio_time(srDur)];
            } else if (!otio_isExternal(ref)) {
                item[@"type"] = @"gap";
                item[@"sourceStartSec"] = @(3600.0);
                item[@"openTag"] = [NSString stringWithFormat:
                    @"<gap name=\"%@\" offset=\"%@\" duration=\"%@\" start=\"3600s\">",
                    otio_esc(child[@"name"] ?: @"Gap"), otio_time(offRT), otio_time(srDur)];
            } else {
                NSString *aid = assets[ref[@"target_url"]] ?: @"r2";
                double srcStartSec = otio_sourceStart(child);
                double srcStartFrames = round(srcStartSec * rate);
                BOOL enabled = child[@"enabled"] == nil || [child[@"enabled"] boolValue];

                // Check for adjacent transitions that eat into this clip's duration.
                // A preceding transition's out_offset eats from this clip's start.
                // A following transition's in_offset eats from this clip's end.
                double eatFromStart = 0; // frames eaten from start by preceding transition
                double eatFromEnd = 0;   // frames eaten from end by following transition
                if (ci > 0) {
                    NSDictionary *prev = primaryChildren[ci - 1];
                    if ([prev[@"OTIO_SCHEMA"] hasPrefix:@"Transition."]) {
                        double outOff = frameVal(prev[@"out_offset"]);
                        if (outOff > 0 && frameVal(prev[@"in_offset"]) > 0) {
                            eatFromStart = outOff; // cross-dissolve eats from our start
                        }
                    }
                }
                if (ci + 1 < pCount) {
                    NSDictionary *next = primaryChildren[ci + 1];
                    if ([next[@"OTIO_SCHEMA"] hasPrefix:@"Transition."]) {
                        double inOff = frameVal(next[@"in_offset"]);
                        if (inOff > 0 && frameVal(next[@"out_offset"]) > 0) {
                            eatFromEnd = inOff; // cross-dissolve eats from our end
                        }
                    }
                }

                // Adjusted duration and source start for transition overlap
                double adjDurFrames = durFrames - eatFromStart - eatFromEnd;
                double adjSrcStartFrames = srcStartFrames + eatFromStart;
                NSDictionary *adjDurRT = @{@"value": @(adjDurFrames), @"rate": @(rate)};
                NSDictionary *adjSrcStartRT = @{@"value": @(adjSrcStartFrames), @"rate": @(rate)};

                // Use <clip> with nested <video> (not <asset-clip>) for spine items.
                // <asset-clip> has a restricted DTD that doesn't allow markers,
                // filter-video, filter-audio, or connected clips as children.
                NSMutableString *tag = [NSMutableString stringWithFormat:
                    @"<clip name=\"%@\" offset=\"%@\" duration=\"%@\" start=\"%@\" format=\"r1\"",
                    otio_esc(child[@"name"] ?: @"Clip"),
                    otio_time(offRT), otio_time(adjDurRT), otio_time(adjSrcStartRT)];
                if (!enabled) [tag appendString:@" enabled=\"0\""];
                [tag appendString:@">"];

                item[@"type"] = @"clip";
                item[@"sourceStartSec"] = @(srcStartSec);
                item[@"assetUrl"] = ref[@"target_url"] ?: @"";
                item[@"openTag"] = tag;

                NSMutableString *cx = item[@"childXml"];

                // DTD requires strict ordering inside <clip>:
                //   1. adjust-* elements (conform, transform, blend, etc.)
                //   2. adjust-volume, adjust-panner
                //   3. timeMap / frame-sampling
                //   4. <video> (with filter-video/filter-audio as children)
                //   5. markers, then connected clips/titles (added later by secondary track loop)

                // Phase 1: adjust-* elements (before timeMap/video)
                NSMutableString *filterXml = [NSMutableString string]; // filters go inside <video>
                NSMutableString *timeMapXml = [NSMutableString string];
                for (NSDictionary *eff in child[@"effects"] ?: @[]) {
                    NSDictionary *fcpxMeta = otio_fcpxMeta(eff);
                    NSString *eName = otio_fcpxEffectName(eff, fcpxMeta);
                    NSString *fcpxElement = otio_fcpxEffectElement(fcpxMeta);
                    NSString *eSchema = eff[@"OTIO_SCHEMA"] ?: @"";

                    if ([eName hasPrefix:@"adjust-"]) {
                        // Adjust elements go directly on <clip>
                        NSMutableString *attrStr = [NSMutableString string];
                        NSDictionary *attrs = otio_dict(fcpxMeta[@"attrs"]) ?: fcpxMeta;
                        for (NSString *key in attrs) {
                            if ([key isEqualToString:@"params"]) continue;
                            if ([key isEqualToString:@"element"]) continue;
                            if ([key isEqualToString:@"resource"]) continue;
                            id val = attrs[key];
                            if ([val isKindOfClass:[NSString class]]) {
                                [attrStr appendFormat:@" %@=\"%@\"", key, otio_esc(val)];
                            }
                        }
                        [cx appendFormat:@"\n                        <%@%@", eName, attrStr];
                        id params = otio_fcpxEffectParams(fcpxMeta);
                        BOOL hasParams = ([params isKindOfClass:[NSDictionary class]] && [(NSDictionary *)params count] > 0) ||
                                         ([params isKindOfClass:[NSArray class]] && [(NSArray *)params count] > 0);
                        if (hasParams) {
                            [cx appendString:@">"];
                            otio_appendParams(cx, params, @"\n                            ");
                            [cx appendFormat:@"\n                        </%@>", eName];
                        } else {
                            [cx appendString:@"/>"];
                        }
                    } else if (fcpxMeta[@"time_map"]) {
                        id rawTimeMap = fcpxMeta[@"time_map"];
                        NSArray *rawEntries = [rawTimeMap isKindOfClass:[NSArray class]] ? rawTimeMap : nil;
                        if ([rawTimeMap isKindOfClass:[NSString class]]) rawEntries = @[rawTimeMap];
                        for (NSString *raw in rawEntries ?: @[]) {
                            if (![raw isKindOfClass:[NSString class]] || raw.length == 0) continue;
                            [timeMapXml appendFormat:@"\n                        %@", raw];
                        }
                    } else if ([eSchema hasPrefix:@"FreezeFrame."]) {
                        [timeMapXml appendFormat:
                            @"\n                        <timeMap>"
                            @"\n                            <timept time=\"0s\" value=\"0s\" interp=\"linear\"/>"
                            @"\n                            <timept time=\"%@\" value=\"0s\" interp=\"linear\"/>"
                            @"\n                        </timeMap>",
                            otio_time(adjDurRT)];
                    } else if ([eSchema hasPrefix:@"LinearTimeWarp."]) {
                        double timeScalar = [eff[@"time_scalar"] doubleValue];
                        if (timeScalar != 0.0 && timeScalar != 1.0) {
                            NSDictionary *mappedEndRT = @{
                                @"value": @(llround((double)adjDurFrames * fabs(timeScalar))),
                                @"rate": adjDurRT[@"rate"] ?: @1
                            };
                            NSString *startValue = timeScalar < 0.0 ? otio_time(mappedEndRT) : @"0s";
                            NSString *endValue = timeScalar < 0.0 ? @"0s" : otio_time(mappedEndRT);
                            [timeMapXml appendFormat:
                                @"\n                        <timeMap>"
                                @"\n                            <timept time=\"0s\" value=\"%@\" interp=\"linear\"/>"
                                @"\n                            <timept time=\"%@\" value=\"%@\" interp=\"linear\"/>"
                                @"\n                        </timeMap>",
                                startValue, otio_time(adjDurRT), endValue];
                        }
                    } else if ([fcpxElement isEqualToString:@"filter-audio"] ||
                               [fcpxMeta[@"type"] isEqualToString:@"audio"]) {
                        // filter-audio goes inside <video> — skip if no valid ref
                        NSString *eRef = otio_fcpxEffectRef(fcpxMeta) ?: @"";
                        if (eRef.length == 0) continue;
                        NSString *mappedRef = effectRefs[eRef] ?: eRef;
                        [filterXml appendFormat:
                            @"\n                            <filter-audio name=\"%@\" ref=\"%@\"/>",
                            otio_esc(eName), mappedRef];
                    } else if (eName.length > 0) {
                        // filter-video goes inside <video> — skip if no valid ref
                        NSString *eRef = otio_fcpxEffectRef(fcpxMeta) ?: @"";
                        if (eRef.length == 0) continue;
                        NSString *mappedRef = effectRefs[eRef] ?: eRef;
                        [filterXml appendFormat:
                            @"\n                            <filter-video name=\"%@\" ref=\"%@\"",
                            otio_esc(eName), mappedRef];
                        id params = otio_fcpxEffectParams(fcpxMeta);
                        BOOL hasParams = ([params isKindOfClass:[NSDictionary class]] && [(NSDictionary *)params count] > 0) ||
                                         ([params isKindOfClass:[NSArray class]] && [(NSArray *)params count] > 0);
                        if (hasParams) {
                            [filterXml appendString:@">"];
                            otio_appendParams(filterXml, params, @"\n                                ");
                            [filterXml appendString:@"\n                            </filter-video>"];
                        } else {
                            [filterXml appendString:@"/>"];
                        }
                    }
                }

                // Phase 2: retime metadata before <video>
                if (timeMapXml.length > 0) {
                    [cx appendString:timeMapXml];
                }

                // Phase 3: <video> child with filters nested inside
                if (filterXml.length > 0) {
                    [cx appendFormat:
                        @"\n                        <video offset=\"%@\" ref=\"%@\" duration=\"%@\">%@"
                        @"\n                        </video>",
                        otio_time(adjSrcStartRT), aid, otio_time(adjDurRT), filterXml];
                } else {
                    [cx appendFormat:
                        @"\n                        <video offset=\"%@\" ref=\"%@\" duration=\"%@\"/>",
                        otio_time(adjSrcStartRT), aid, otio_time(adjDurRT)];
                }

                // Phase 4: Markers (after video, before connected clips)
                for (NSDictionary *m in child[@"markers"] ?: @[]) {
                    NSDictionary *fcpxMeta = otio_fcpxMeta(m);
                    NSString *markerType = fcpxMeta[@"marker_type"] ?: @"marker";
                    NSString *startStr = otio_time(m[@"marked_range"][@"start_time"]);
                    NSString *durStr = otio_time(m[@"marked_range"][@"duration"]);
                    NSString *name = otio_esc(m[@"name"] ?: @"Marker");

                    if ([markerType isEqualToString:@"chapter-marker"]) {
                        NSString *posterOff = fcpxMeta[@"posterOffset"] ?: @"0s";
                        [cx appendFormat:
                            @"\n                        <chapter-marker start=\"%@\" duration=\"%@\" value=\"%@\" posterOffset=\"%@\"/>",
                            startStr, durStr, name, posterOff];
                    } else {
                        NSMutableString *attrs = [NSMutableString stringWithFormat:
                            @"start=\"%@\" duration=\"%@\" value=\"%@\"", startStr, durStr, name];
                        NSString *color = m[@"color"];
                        if ([color isEqualToString:@"RED"]) {
                            [attrs appendString:@" completed=\"0\""];
                        } else if ([color isEqualToString:@"GREEN"]) {
                            [attrs appendString:@" completed=\"1\""];
                        }
                        [cx appendFormat:@"\n                        <%@ %@/>", markerType, attrs];
                    }
                }
                // Phase 5: Connected clips/titles are added later by the secondary track loop

                // Advance by adjusted duration (transitions eat into clip edges)
                runFrames += adjDurFrames;
                goto clipDone;
            }
            runFrames += durFrames; // non-external clips (gaps)
            clipDone:;
        } else {
            // Unknown schema — treat as gap
            runFrames += durFrames;
        }
        [spineItems addObject:item];
    }
    return runFrames;
}

void otio_attachConnectedClips(NSArray *videoTracks, NSArray *audioTracks, NSArray *spineItems,
    double fps, NSDictionary *assets, NSString *basicTitleEffectId) {
    // ---- Attach connected clips from secondary video tracks (lane 1, 2, ...) ----
    for (NSInteger ti = 1; ti < videoTracks.count; ti++) {
        NSDictionary *secTrack = videoTracks[ti];
        int lane = (int)ti;
        double secOff = 0; // in seconds

        for (NSDictionary *child in secTrack[@"children"] ?: @[]) {
            NSString *schema = child[@"OTIO_SCHEMA"] ?: @"";
            double durSec = otio_sec(child[@"source_range"][@"duration"]);
            double clipRate = [child[@"source_range"][@"duration"][@"rate"] doubleValue] ?: fps;

            if ([schema hasPrefix:@"Clip."]) {
                NSDictionary *ref = otio_mediaRef(child);
                NSString *refSchema = ref[@"OTIO_SCHEMA"] ?: @"";

                if (otio_isTitleGenerator(ref)) {
                    // Connected title clip — build <title> with lane attribute
                    for (NSMutableDictionary *si in spineItems) {
                        double siStart = [si[@"timelineStartSec"] doubleValue];
                        double siEnd = siStart + [si[@"timelineDurSec"] doubleValue];
                        if (secOff >= siStart - 0.001 && secOff < siEnd + 0.001) {
                            double relOffSec = [si[@"sourceStartSec"] doubleValue] + (secOff - siStart);
                            double relOffFrames = round(relOffSec * clipRate);
                            NSDictionary *offRT = @{@"value": @(relOffFrames), @"rate": @(clipRate)};
                            NSDictionary *durRT = child[@"source_range"][@"duration"];

                            static int connTsCounter = 100;
                            NSString *titleXml = otio_buildTitleElement(child, ref,
                                otio_time(offRT), otio_time(durRT), &connTsCounter, basicTitleEffectId);
                            // Inject lane attribute into the title opening tag
                            NSString *connTitle = [titleXml stringByReplacingOccurrencesOfString:@" start=\"3600s\""
                                withString:[NSString stringWithFormat:@" lane=\"%d\" start=\"3600s\"", lane]];
                            NSMutableString *cx = si[@"childXml"];
                            [cx appendFormat:@"\n                        %@", connTitle];
                            break;
                        }
                    }
                } else if ([refSchema hasPrefix:@"GeneratorReference."]) {
                    // Ignore non-title generators on secondary lanes for now.
                } else if (otio_isExternal(ref)) {
                    NSString *aid = assets[ref[@"target_url"]] ?: @"r2";
                    double srcStart = otio_sourceStart(child);

                    for (NSMutableDictionary *si in spineItems) {
                        double siStart = [si[@"timelineStartSec"] doubleValue];
                        double siEnd = siStart + [si[@"timelineDurSec"] doubleValue];
                        if (secOff >= siStart - 0.001 && secOff < siEnd + 0.001) {
                            double relOffSec = [si[@"sourceStartSec"] doubleValue] + (secOff - siStart);
                            double relOffFrames = round(relOffSec * clipRate);
                            NSDictionary *offRT = @{@"value": @(relOffFrames), @"rate": @(clipRate)};
                            NSDictionary *srcRT = @{@"value": @(round(srcStart * clipRate)), @"rate": @(clipRate)};

                            NSMutableString *cx = si[@"childXml"];
                            [cx appendFormat:
                                @"\n                        <asset-clip name=\"%@\" ref=\"%@\" lane=\"%d\""
                                @" offset=\"%@\" duration=\"%@\" format=\"r1\"",
                                otio_esc(child[@"name"] ?: @"Clip"), aid, lane,
                                otio_time(offRT), otio_time(child[@"source_range"][@"duration"])];
                            if (srcStart > 0.001) {
                                [cx appendFormat:@" start=\"%@\"", otio_time(srcRT)];
                            }
                            [cx appendString:@"/>"];
                            break;
                        }
                    }
                }
            }
            if (![schema hasPrefix:@"Transition."]) secOff += durSec;
        }
    }

    // ---- Attach connected audio clips (lane -1, -2, ...) ----
    // Match audio to spine items by asset reference (same source media)
    // rather than by timeline position — transitions cause position drift
    // between video and audio tracks.
    for (NSInteger ai = 0; ai < audioTracks.count; ai++) {
        NSDictionary *aTrack = audioTracks[ai];
        int lane = -(int)(ai + 1);

        for (NSDictionary *child in aTrack[@"children"] ?: @[]) {
            NSString *schema = child[@"OTIO_SCHEMA"] ?: @"";
            if (![schema hasPrefix:@"Clip."]) continue;

            NSDictionary *ref = otio_mediaRef(child);
            if (!otio_isExternal(ref)) continue;

            NSString *audioUrl = ref[@"target_url"];
            NSString *aid = assets[audioUrl] ?: @"r2";
            double clipRate = [child[@"source_range"][@"duration"][@"rate"] doubleValue] ?: fps;
            double audioSrcStart = otio_sourceStart(child);

            // Find the spine item that uses the SAME asset (matched by URL)
            for (NSMutableDictionary *si in spineItems) {
                NSString *siAssetUrl = si[@"assetUrl"];
                if (!siAssetUrl || ![siAssetUrl isEqualToString:audioUrl]) continue;

                // Audio offset = same as the parent clip's source start
                double srcStartFrames = round([si[@"sourceStartSec"] doubleValue] * clipRate);
                NSDictionary *offRT = @{@"value": @(srcStartFrames), @"rate": @(clipRate)};

                NSMutableString *cx = si[@"childXml"];
                [cx appendFormat:
                    @"\n                        <audio ref=\"%@\" lane=\"%d\""
                    @" offset=\"%@\" duration=\"%@\" role=\"dialogue\"/>",
                    aid, lane, otio_time(offRT),
                    otio_time(child[@"source_range"][@"duration"])];
                break;
            }
        }
    }
}

//
//  SpliceKitAssemblyFCPXML.m
//  Serializes random beat assembly plans to FCPXML.
//

#import "SpliceKitAssemblyInternal.h"

static NSString *SpliceKit_escapeXMLString(NSString *value) {
    NSString *escaped = value ?: @"";
    escaped = [escaped stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    return escaped;
}

static NSString *SpliceKit_fcpxmlTimeString(double seconds, SpliceKit_CMTime frameDuration) {
    if (!isfinite(seconds) || seconds <= 0.000001) return @"0s";
    if (frameDuration.timescale <= 0 || frameDuration.value <= 0) {
        long long millis = llround(seconds * 1000.0);
        return [NSString stringWithFormat:@"%lld/1000s", millis];
    }

    double frameSeconds = SpliceKit_secondsFromTime(frameDuration);
    long long frames = llround(seconds / MAX(frameSeconds, 0.000001));
    long long value = frames * frameDuration.value;
    if (value == 0) value = frameDuration.value;
    return [NSString stringWithFormat:@"%lld/%ds", value, frameDuration.timescale];
}

static NSString *SpliceKit_fcpxmlTimeStringForFrameCount(long long frameCount,
                                                         SpliceKit_CMTime frameDuration) {
    if (frameCount <= 0) return @"0s";
    long long value = frameCount * frameDuration.value;
    return [NSString stringWithFormat:@"%lld/%ds", value, frameDuration.timescale];
}

NSString *SpliceKit_buildRandomClipAssemblyFCPXML(NSArray<NSMutableDictionary *> *plan,
                                                         NSString *projectName,
                                                         NSString *eventName,
                                                         SpliceKit_CMTime frameDuration,
                                                         NSString *songMediaURL,
                                                         long long totalDurationFrames,
                                                         NSString **errorOut) {
    NSMutableDictionary<NSString *, NSDictionary *> *mediaResources = [NSMutableDictionary dictionary];
    NSInteger resourceIndex = 0;

    for (NSMutableDictionary *entry in plan) {
        if (![entry[@"status"] isEqualToString:@"planned"]) continue;

        NSString *mediaURL = [entry[@"mediaURL"] isKindOfClass:[NSString class]] ? entry[@"mediaURL"] : @"";
        if (mediaURL.length == 0) {
            NSString *clipHandle = [entry[@"clipHandle"] isKindOfClass:[NSString class]] ? entry[@"clipHandle"] : @"";
            id browserClip = clipHandle.length > 0 ? SpliceKit_resolveHandle(clipHandle) : nil;
            mediaURL = SpliceKit_getMediaURLForClip(browserClip) ?: @"";
            if (mediaURL.length > 0) entry[@"mediaURL"] = mediaURL;
        }
        if (mediaURL.length == 0) {
            if (errorOut) {
                *errorOut = [NSString stringWithFormat:@"Clip '%@' is missing a browser media URL, so it cannot be assembled via FCPXML",
                             entry[@"clipName"] ?: @"Clip"];
            }
            return nil;
        }
        if (!mediaResources[mediaURL]) {
            mediaResources[mediaURL] = @{
                @"id": [NSString stringWithFormat:@"r%ld", (long)++resourceIndex],
                @"url": mediaURL,
            };
        }
    }

    if (songMediaURL.length == 0 && totalDurationFrames > 0) {
        if (errorOut) *errorOut = @"The selected song does not expose a media URL, so it cannot be attached in the FCPXML build";
        return nil;
    }

    NSString *uid = [[[NSUUID UUID] UUIDString] substringToIndex:8];
    NSString *formatId = [NSString stringWithFormat:@"fmt_%@", uid];
    NSString *frameDurationString = SpliceKit_fcpxmlTimeStringForFrameCount(1, frameDuration);
    NSString *sequenceDurationString = SpliceKit_fcpxmlTimeStringForFrameCount(totalDurationFrames, frameDuration);
    NSString *escapedProject = SpliceKit_escapeXMLString(projectName ?: @"Beat Random Cut");
    NSString *escapedEvent = SpliceKit_escapeXMLString(eventName.length > 0 ? eventName : @"SpliceKit Tests");

    NSMutableString *xml = [NSMutableString string];
    [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
    [xml appendString:@"<!DOCTYPE fcpxml>\n\n"];
    [xml appendString:@"<fcpxml version=\"1.14\">\n"];
    [xml appendString:@"    <resources>\n"];
    [xml appendFormat:@"        <format id=\"%@\" name=\"FFVideoFormatCustom\" frameDuration=\"%@\" width=\"1920\" height=\"1080\"/>\n",
                      formatId, frameDurationString];

    for (NSString *urlKey in mediaResources) {
        NSDictionary *res = mediaResources[urlKey];
        [xml appendFormat:@"        <asset id=\"%@\" name=\"%@\" hasVideo=\"1\" format=\"%@\" hasAudio=\"1\" videoSources=\"1\" audioSources=\"1\" audioChannels=\"2\" audioRate=\"48000\">\n",
                          res[@"id"], res[@"id"], formatId];
        [xml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"/>\n",
                          SpliceKit_escapeXMLString(res[@"url"])];
        [xml appendString:@"        </asset>\n"];
    }

    if (songMediaURL.length > 0) {
        [xml appendString:@"        <asset id=\"song_audio\" name=\"Music\" hasAudio=\"1\" audioSources=\"1\" audioChannels=\"2\" audioRate=\"48000\">\n"];
        [xml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"/>\n",
                          SpliceKit_escapeXMLString(songMediaURL)];
        [xml appendString:@"        </asset>\n"];
    }

    [xml appendString:@"    </resources>\n"];
    [xml appendString:@"    <library>\n"];
    [xml appendFormat:@"        <event name=\"%@\">\n", escapedEvent];
    [xml appendFormat:@"            <project name=\"%@\">\n", escapedProject];
    [xml appendFormat:@"                <sequence format=\"%@\" duration=\"%@\" tcStart=\"0s\" tcFormat=\"NDF\" audioLayout=\"stereo\" audioRate=\"48k\">\n",
                      formatId, sequenceDurationString];
    [xml appendString:@"                    <spine>\n"];

    BOOL attachedSong = NO;
    for (NSMutableDictionary *entry in plan) {
        long long offsetFrames = [entry[@"timelineOffsetFrames"] longLongValue];
        long long durationFrames = [entry[@"durationFrames"] longLongValue];
        NSString *offsetString = SpliceKit_fcpxmlTimeStringForFrameCount(offsetFrames, frameDuration);
        NSString *durationString = SpliceKit_fcpxmlTimeStringForFrameCount(durationFrames, frameDuration);
        NSString *clipName = SpliceKit_escapeXMLString(entry[@"clipName"] ?: @"Clip");
        BOOL addSongChild = (!attachedSong && songMediaURL.length > 0);

        if ([entry[@"status"] isEqualToString:@"gap"]) {
            if (addSongChild) {
                [xml appendFormat:@"                        <gap name=\"%@\" offset=\"%@\" duration=\"%@\">\n",
                                  clipName, offsetString, durationString];
                [xml appendFormat:@"                            <asset-clip ref=\"song_audio\" lane=\"-1\" name=\"Music\" offset=\"0s\" duration=\"%@\" start=\"0s\"/>\n",
                                  sequenceDurationString];
                [xml appendString:@"                        </gap>\n"];
                attachedSong = YES;
            } else {
                [xml appendFormat:@"                        <gap name=\"%@\" offset=\"%@\" duration=\"%@\"/>\n",
                                  clipName, offsetString, durationString];
            }
            continue;
        }

        NSString *mediaURL = entry[@"mediaURL"];
        NSDictionary *resource = mediaResources[mediaURL];
        NSString *inString = SpliceKit_fcpxmlTimeStringForFrameCount([entry[@"inFrames"] longLongValue], frameDuration);

        if (addSongChild) {
            [xml appendFormat:@"                        <asset-clip ref=\"%@\" name=\"%@\" offset=\"%@\" duration=\"%@\" start=\"%@\">\n",
                              resource[@"id"], clipName, offsetString, durationString, inString];
            // Connected clip offset is in parent's local time coordinates.
            // Anchor the song at the parent clip's start (in-point) so it
            // lines up with the parent's first visible frame on the timeline.
            [xml appendFormat:@"                            <asset-clip ref=\"song_audio\" lane=\"-1\" name=\"Music\" offset=\"%@\" duration=\"%@\" start=\"0s\"/>\n",
                              inString, sequenceDurationString];
            [xml appendString:@"                        </asset-clip>\n"];
            attachedSong = YES;
        } else {
            [xml appendFormat:@"                        <asset-clip ref=\"%@\" name=\"%@\" offset=\"%@\" duration=\"%@\" start=\"%@\"/>\n",
                              resource[@"id"], clipName, offsetString, durationString, inString];
        }
    }

    [xml appendString:@"                    </spine>\n"];
    [xml appendString:@"                </sequence>\n"];
    [xml appendString:@"            </project>\n"];
    [xml appendString:@"        </event>\n"];
    [xml appendString:@"    </library>\n"];
    [xml appendString:@"</fcpxml>\n"];
    return xml;
}

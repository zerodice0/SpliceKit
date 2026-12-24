//
//  SpliceKitMontageAssemble.m
//  Writes and imports FCPXML for montage plans.
//

#import "SpliceKitMontageInternal.h"
#import "SpliceKitAssemblyInternal.h"
#import "SpliceKitFlexMusicInternal.h"

static NSString *SpliceKit_montageXML(NSArray<NSDictionary *> *plan, NSString *projectName, NSURL *songURL,
                                     double totalDuration) {
    NSMutableDictionary<NSString *, NSString *> *resourceIDs = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in plan) {
        NSString *url = entry[@"mediaURL"];
        if (url.length && !resourceIDs[url]) {
            resourceIDs[url] = [NSString stringWithFormat:@"r%lu", (unsigned long)(101 + resourceIDs.count)];
        }
    }

    NSString *fmtId = [@"fmt_" stringByAppendingString:[NSUUID.UUID.UUIDString substringToIndex:8]];
    NSMutableString *xml = [NSMutableString stringWithString:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE fcpxml>\n\n"
        @"<fcpxml version=\"1.14\">\n    <resources>\n"];
    [xml appendFormat:@"        <format id=\"%@\" name=\"FFVideoFormat1080p24\" "
        @"frameDuration=\"100/2400s\" width=\"1920\" height=\"1080\"/>\n", fmtId];
    for (NSString *url in resourceIDs) {
        NSString *resourceID = resourceIDs[url];
        [xml appendFormat:@"        <asset id=\"%@\" name=\"%@\" hasVideo=\"1\" "
            @"format=\"%@\" hasAudio=\"1\" videoSources=\"1\" "
            @"audioSources=\"1\" audioChannels=\"2\" audioRate=\"44100\">\n"
            @"            <media-rep kind=\"original-media\" src=\"%@\"/>\n"
            @"        </asset>\n", resourceID, resourceID, fmtId, SpliceKit_escapeXMLString(url)];
    }
    if (songURL) {
        [xml appendFormat:@"        <asset id=\"song_audio\" name=\"Music\" "
            @"hasAudio=\"1\" audioSources=\"1\" audioChannels=\"2\" audioRate=\"44100\">\n"
            @"            <media-rep kind=\"original-media\" src=\"%@\"/>\n"
            @"        </asset>\n", SpliceKit_escapeXMLString(songURL.absoluteString)];
    }

    long long totalFrames = (long long)(totalDuration * 24);
    [xml appendFormat:@"    </resources>\n    <library>\n        <event name=\"Montage\">\n"
        @"            <project name=\"%@\">\n"
        @"                <sequence format=\"%@\" duration=\"%lld00/2400s\" tcStart=\"0s\" "
        @"tcFormat=\"NDF\" audioLayout=\"stereo\" audioRate=\"48k\">\n"
        @"                    <spine>\n", SpliceKit_escapeXMLString(projectName), fmtId, totalFrames];

    long long offset = 0;
    for (NSDictionary *entry in plan) {
        long long frames = MAX(1LL, (long long)([entry[@"durationSeconds"] doubleValue] * 24));
        long long start = (long long)([entry[@"inSeconds"] doubleValue] * 24);
        NSString *name = SpliceKit_escapeXMLString(entry[@"clipName"] ?: @"Clip");
        NSString *url = entry[@"mediaURL"];
        NSString *resourceID = url.length ? resourceIDs[url] : nil;
        NSString *tag = resourceID ? @"asset-clip" : @"gap";
        [xml appendFormat:@"                        <%@ name=\"%@\" offset=\"%lld00/2400s\" "
            @"duration=\"%lld00/2400s\"", tag, name, offset, frames];
        if (resourceID) [xml appendFormat:@" ref=\"%@\" start=\"%lld00/2400s\"", resourceID, start];
        if (songURL && offset == 0) {
            long long anchor = resourceID ? start : 0;
            [xml appendFormat:@">\n                            <asset-clip ref=\"song_audio\" lane=\"-1\" "
                @"name=\"Music\" offset=\"%lld00/2400s\" duration=\"%lld00/2400s\" start=\"0s\"/>\n"
                @"                        </%@>\n", anchor, totalFrames, tag];
        } else {
            [xml appendString:@"/>\n"];
        }
        offset += frames;
    }
    [xml appendString:@"                    </spine>\n                </sequence>\n            </project>\n"
        @"        </event>\n    </library>\n</fcpxml>\n"];
    return xml;
}

static NSString *SpliceKit_writeMontageXML(NSString *xml, NSString *base, NSString **failure) {
    NSString *path = [base stringByAppendingPathExtension:@"fcpxml"];
    NSURL *url = [NSURL fileURLWithPath:path];
    NSError *error = nil;
    if (![xml writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
        *failure = error.localizedDescription ?: @"Could not write montage FCPXML";
        return nil;
    }

    SpliceKit_executeOnMainThreadAsync(^{
        id delegate = NSApp.delegate;
        SEL openSel = @selector(openXMLDocumentWithURL:bundleURL:display:sender:);
        if (![delegate respondsToSelector:openSel]) {
            SpliceKit_log(@"Could not import montage FCPXML: %@", path);
            return;
        }
        ((void (*)(id, SEL, id, id, BOOL, id))objc_msgSend)(delegate, openSel, url, nil, YES, nil);
    });
    return path;
}

// ---------- 8. montage.assemble ----------
NSDictionary *SpliceKit_handleMontageAssemble(NSDictionary *params) {
    NSArray *editPlan = params[@"editPlan"];
    if (![editPlan isKindOfClass:[NSArray class]] || editPlan.count == 0) {
        return @{@"error": @"editPlan array parameter required"};
    }
    NSString *projectName = SpliceKit_jsonString(params[@"projectName"] ?: @"SpliceKit Montage");
    NSString *songFile = SpliceKit_jsonString(params[@"songFile"] ?: @"");
    if (!projectName || !songFile) return @{@"error": @"projectName and songFile must be strings"};

    double totalDuration = 0, spineDuration = 0;
    for (id item in editPlan) {
        if (![item isKindOfClass:[NSDictionary class]]) return @{@"error": @"Each editPlan entry must be an object"};
        NSDictionary *entry = item;
        NSNumber *start = SpliceKit_jsonNumber(entry[@"timelineStartSeconds"] ?: @0);
        NSNumber *duration = SpliceKit_jsonNumber(entry[@"durationSeconds"] ?: @0);
        NSNumber *sourceIn = SpliceKit_jsonNumber(entry[@"inSeconds"] ?: @0);
        if (!start || !duration || !sourceIn || start.doubleValue < 0 || duration.doubleValue < 0 ||
            !(sourceIn.doubleValue >= 0 && sourceIn.doubleValue < 0x1p63 / 24.0)) {
            return @{@"error": @"Edit plan times must be finite, nonnegative seconds within the supported range"};
        }
        if (!SpliceKit_jsonString(entry[@"mediaURL"] ?: @"") || !SpliceKit_jsonString(entry[@"clipName"] ?: @"")) {
            return @{@"error": @"Edit plan mediaURL and clipName must be strings"};
        }
        totalDuration = MAX(totalDuration, start.doubleValue + duration.doubleValue);
        spineDuration += MAX(1.0 / 24.0, duration.doubleValue);
    }
    NSString *failure = SpliceKit_flexMusicDurationError(totalDuration) ?: SpliceKit_flexMusicDurationError(spineDuration);
    if (failure) return @{@"error": failure};
    NSURL *songURL = songFile.length ? [NSURL fileURLWithPath:songFile] : nil;
    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [@"splicekit_montage_" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *xml = SpliceKit_montageXML(editPlan, projectName, songURL, totalDuration);
    NSString *path = SpliceKit_writeMontageXML(xml, base, &failure);
    if (!path) return @{@"error": failure};
    return @{@"status": @"ok", @"projectName": projectName, @"clipCount": @(editPlan.count),
             @"totalDurationSeconds": @(totalDuration), @"hasSongAudio": @(songURL != nil),
             @"fcpxmlPath": path, @"message": @"Montage FCPXML written. Importing..."};
}

NSDictionary *SpliceKit_writeAutomaticMontage(const SpliceKit_AutoMontage *montage) {
    NSMutableDictionary<NSString *, NSString *> *urls = [NSMutableDictionary dictionary];
    NSProcessInfo *clock = NSProcessInfo.processInfo;
    NSTimeInterval lookupDeadline = clock.systemUptime + 20;
    NSMutableArray *plan = montage->editPlan;
    for (NSMutableDictionary *entry in plan) {
        NSString *handle = entry[@"clipHandle"];
        NSString *url = urls[handle];
        if (!url) {
            if (clock.systemUptime >= lookupDeadline) return @{@"error": @"Montage media lookup exceeded 20 seconds"};
            id clip = SpliceKit_resolveHandle(handle);
            BOOL timedOut = NO;
            url = SpliceKit_getMediaURLForClipWithTimeoutStatus(clip, &timedOut) ?: @"";
            if (clock.systemUptime >= lookupDeadline) return @{@"error": @"Montage media lookup exceeded 20 seconds"};
            if (timedOut) SpliceKit_log(@"Montage media lookup timed out for '%@'; leaving a gap", entry[@"clipName"]);
            urls[handle] = url;
        }
        entry[@"mediaURL"] = url;
    }

    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [@"splicekit_montage_auto_" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSURL *songURL = [NSURL fileURLWithPath:[base stringByAppendingPathExtension:@"m4a"]];
    NSString *renderError = SpliceKit_exportFlexMusicRendition(montage->rendition, songURL, NO);
    if (renderError) {
        SpliceKit_log(@"Could not render the montage soundtrack: %@", renderError);
        songURL = nil;
    }

    NSString *failure = nil;
    NSString *xml = SpliceKit_montageXML(plan, montage->projectName, songURL, montage->montageDuration);
    NSString *path = SpliceKit_writeMontageXML(xml, base, &failure);
    if (!path) {
        if (songURL) [NSFileManager.defaultManager removeItemAtURL:songURL error:NULL];
        return @{@"error": failure};
    }
    return @{@"status": @"ok", @"projectName": montage->projectName, @"clipCount": @(plan.count),
             @"totalDurationSeconds": @(montage->montageDuration), @"songRendered": songURL ? @YES : @NO,
             @"style": montage->style, @"cutPoints": @(montage->sortedCuts.count), @"fcpxmlPath": path,
             @"message": @"Auto montage FCPXML written. Importing..."};
}

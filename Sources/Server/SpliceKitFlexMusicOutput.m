//
//  SpliceKitFlexMusicOutput.m
//  Renders FlexMusic songs and adds them to the active timeline.
//

#import "SpliceKitFlexMusicInternal.h"
#import "SpliceKitAssemblyInternal.h"
#import <stdatomic.h>

NSString *SpliceKit_exportFlexMusicRendition(id rendition, NSURL *outputURL, BOOL wav) {
    if (NSThread.isMainThread) return @"FlexMusic export must run off the main thread";

    __block AVAsset *composition = nil;
    __block AVAudioMix *audioMix = nil;
    SpliceKit_executeOnMainThread(^{
        SEL compSel = @selector(avCompositionWithAudioMix:includeShortenedOutroFadeOut:);
        if ([rendition respondsToSelector:compSel]) {
            __unsafe_unretained id mix = nil;
            composition = ((id (*)(id, SEL, __unsafe_unretained id *, BOOL))objc_msgSend)(
                rendition, compSel, &mix, YES);
            audioMix = mix;
        }
        if (!composition && [rendition respondsToSelector:@selector(avComposition)]) {
            composition = ((id (*)(id, SEL))objc_msgSend)(rendition, @selector(avComposition));
        }
    });
    if (!composition) return @"Could not get AVComposition from rendition";

    AVAssetExportSession *session = [AVAssetExportSession exportSessionWithAsset:composition
        presetName:wav ? AVAssetExportPresetPassthrough : AVAssetExportPresetAppleM4A];
    if (!session) return @"Could not create AVAssetExportSession";
    session.outputURL = outputURL;
    session.outputFileType = wav ? AVFileTypeWAVE : AVFileTypeAppleM4A;
    if (audioMix) session.audioMix = audioMix;

    enum { Pending, Finished, TimedOut };
    __block _Atomic int state = Pending;
    dispatch_semaphore_t complete = dispatch_semaphore_create(0);
    [session exportAsynchronouslyWithCompletionHandler:^{
        if (atomic_exchange(&state, Finished) == TimedOut) {
            // The exporter may still be writing when the caller times out.
            [NSFileManager.defaultManager removeItemAtURL:outputURL error:NULL];
        }
        dispatch_semaphore_signal(complete);
    }];
    if (dispatch_semaphore_wait(complete, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC))) {
        int expected = Pending;
        if (atomic_compare_exchange_strong(&state, &expected, TimedOut)) {
            [session cancelExport];
            return @"Export timed out after 30 seconds";
        }
    }
    if (session.status == AVAssetExportSessionStatusCompleted) return nil;
    [NSFileManager.defaultManager removeItemAtURL:outputURL error:NULL];
    return session.error.localizedDescription ?: @"Export failed";
}

static BOOL SpliceKit_flexMusicOutputIsDirectory(NSURL *url) {
    BOOL isDirectory = NO;
    [NSFileManager.defaultManager fileExistsAtPath:url.path isDirectory:&isDirectory];
    return isDirectory;
}

// ---------- 4. flexmusic.renderToFile ----------
NSDictionary *SpliceKit_handleFlexMusicRender(NSDictionary *params) {
    NSString *songUID = SpliceKit_jsonString(params[@"songUID"]);
    NSString *handle = SpliceKit_jsonString(params[@"handle"]);
    NSString *outputPath = SpliceKit_jsonString(params[@"outputPath"]);
    NSString *format = SpliceKit_jsonString(params[@"format"] ?: @"m4a");
    NSNumber *duration = SpliceKit_jsonNumber(params[@"durationSeconds"]);
    if (!songUID.length && !handle.length) return @{@"error": @"songUID or handle parameter required"};
    NSString *durationError = SpliceKit_flexMusicDurationError(duration.doubleValue);
    if (durationError) return @{@"error": durationError};
    BOOL wav = [format isEqualToString:@"wav"];
    if (!wav && ![format isEqualToString:@"m4a"]) return @{@"error": @"format must be m4a or wav"};
    if (params[@"outputPath"] && !outputPath.length) return @{@"error": @"outputPath must be a nonempty file path"};
    if (NSThread.isMainThread) return @{@"error": @"FlexMusic export must run off the main thread"};

    if (!outputPath) {
        outputPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"splicekit_flexmusic_%@.%@", NSUUID.UUID.UUIDString, format]];
    }
    NSURL *destination = [NSURL fileURLWithPath:outputPath];
    if (SpliceKit_flexMusicOutputIsDirectory(destination)) return @{@"error": @"outputPath is a directory"};

    __block id rendition = nil;
    __block NSString *failure = @"Could not get rendition for export";
    SpliceKit_executeOnMainThread(^{
        id song = SpliceKit_resolveFlexMusicSong(handle, songUID);
        if (!song) { failure = @"Song not found"; return; }
        rendition = SpliceKit_flexMusicRendition(song, duration.doubleValue, @{});
    });
    if (!rendition) return @{@"error": failure};

    NSURL *staging = [[destination URLByDeletingLastPathComponent] URLByAppendingPathComponent:
        [NSString stringWithFormat:@".splicekit_%@.%@", NSUUID.UUID.UUIDString, format] isDirectory:NO];
    failure = SpliceKit_exportFlexMusicRendition(rendition, staging, wav);
    if (failure) return @{@"error": failure};

    NSFileManager *fm = NSFileManager.defaultManager;
    @try {
        BOOL isDirectory = NO;
        BOOL exists = [fm fileExistsAtPath:destination.path isDirectory:&isDirectory];
        if (isDirectory) return @{@"error": @"outputPath is a directory"};
        NSError *error = nil;
        BOOL installed = exists ? [fm replaceItemAtURL:destination withItemAtURL:staging backupItemName:nil
            options:0 resultingItemURL:NULL error:&error] : [fm moveItemAtURL:staging toURL:destination error:&error];
        if (!installed) return @{@"error": error.localizedDescription ?: @"Could not install exported song"};
    } @finally {
        [fm removeItemAtURL:staging error:NULL];
    }
    NSNumber *size = [fm attributesOfItemAtPath:destination.path error:NULL][NSFileSize];
    return @{@"status": @"ok", @"path": outputPath, @"format": format,
             @"durationSeconds": duration, @"fileSizeBytes": size ?: @0};
}

static NSString *SpliceKit_flexMusicImportXML(NSString *songName, NSURL *url, double duration) {
    int frames = MAX(1, (int)(duration * 24));
    NSString *name = SpliceKit_escapeXMLString(songName);
    NSString *uid = [NSUUID.UUID.UUIDString substringToIndex:8];
    return [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        @"<!DOCTYPE fcpxml>\n\n"
        @"<fcpxml version=\"1.14\">\n"
        @"    <resources>\n"
        @"        <format id=\"fmt_%@\" frameDuration=\"100/2400s\" width=\"1920\" "
        @"height=\"1080\" name=\"FFVideoFormat1080p24\"/>\n"
        @"        <asset id=\"fm_%@\" hasAudio=\"1\" hasVideo=\"0\" "
        @"audioSources=\"1\" audioChannels=\"2\" audioRate=\"44100\" name=\"%@\">\n"
        @"            <media-rep kind=\"original-media\" src=\"%@\"/>\n"
        @"        </asset>\n"
        @"    </resources>\n"
        @"    <library>\n"
        @"        <event name=\"FlexMusic Import\">\n"
        @"            <project name=\"%@ Audio\">\n"
        @"                <sequence format=\"fmt_%@\" tcStart=\"0s\" tcFormat=\"NDF\" "
        @"audioLayout=\"stereo\" audioRate=\"48k\">\n"
        @"                    <spine>\n"
        @"                        <asset-clip ref=\"fm_%@\" name=\"%@\" "
        @"duration=\"%d00/2400s\" start=\"0s\"/>\n"
        @"                    </spine>\n"
        @"                </sequence>\n"
        @"            </project>\n"
        @"        </event>\n"
        @"    </library>\n"
        @"</fcpxml>\n", uid, uid, name, SpliceKit_escapeXMLString(url.absoluteString),
        name, uid, uid, name, frames];
}

// ---------- 5. flexmusic.addToTimeline ----------
NSDictionary *SpliceKit_handleFlexMusicAddToTimeline(NSDictionary *params) {
    NSString *songUID = SpliceKit_jsonString(params[@"songUID"]);
    NSString *handle = SpliceKit_jsonString(params[@"handle"]);
    if (!songUID.length && !handle.length) return @{@"error": @"songUID or handle parameter required"};
    if (NSThread.isMainThread) return @{@"error": @"FlexMusic export must run off the main thread"};

    NSNumber *requested = SpliceKit_jsonNumber(params[@"durationSeconds"] ?: @0);
    BOOL useTimelineDuration = requested && requested.doubleValue == 0.0;
    __block double duration = requested.doubleValue;
    __block NSString *failure = useTimelineDuration ? nil : SpliceKit_flexMusicDurationError(duration);
    if (failure) return @{@"error": failure};
    __block NSString *songName = nil;
    __block id rendition = nil;
    SpliceKit_executeOnMainThread(^{
        if (useTimelineDuration) {
            id timeline = SpliceKit_getActiveTimelineModule();
            id sequence = [timeline respondsToSelector:@selector(sequence)]
                ? ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence)) : nil;
            SEL rangeSel = @selector(clippedRange);
            CMTime time = [sequence respondsToSelector:rangeSel]
                ? ((CMTimeRange (*)(id, SEL))STRET_MSG)(sequence, rangeSel).duration : kCMTimeInvalid;
            duration = CMTIME_IS_NUMERIC(time) && time.value > 0 ? CMTimeGetSeconds(time) : 30.0;
            failure = SpliceKit_flexMusicDurationError(duration);
            if (failure) return;
        }
        id song = SpliceKit_resolveFlexMusicSong(handle, songUID);
        if (!song) { failure = @"Song not found"; return; }
        songName = [song respondsToSelector:@selector(name)]
            ? ((id (*)(id, SEL))objc_msgSend)(song, @selector(name)) : nil;
        rendition = SpliceKit_flexMusicRendition(song, duration, @{});
    });
    if (!rendition) return @{@"error": failure ?: @"Could not get rendition for timeline insertion"};
    songName = songName ?: @"FlexMusic";

    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [@"splicekit_flexmusic_" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSURL *audioURL = [NSURL fileURLWithPath:[base stringByAppendingPathExtension:@"m4a"]];
    failure = SpliceKit_exportFlexMusicRendition(rendition, audioURL, NO);
    if (failure) return @{@"error": failure};

    NSURL *xmlURL = [NSURL fileURLWithPath:[base stringByAppendingPathExtension:@"fcpxml"]];
    NSError *writeError = nil;
    if (![SpliceKit_flexMusicImportXML(songName, audioURL, duration) writeToURL:xmlURL atomically:YES
            encoding:NSUTF8StringEncoding error:&writeError]) {
        [NSFileManager.defaultManager removeItemAtURL:audioURL error:NULL];
        return @{@"error": writeError.localizedDescription ?: @"Could not write FlexMusic FCPXML"};
    }

    failure = @"Could not open FlexMusic FCPXML";
    SpliceKit_executeOnMainThread(^{
        id delegate = NSApp.delegate;
        SEL openSel = @selector(openXMLDocumentWithURL:bundleURL:display:sender:);
        if (![delegate respondsToSelector:openSel]) return;
        ((void (*)(id, SEL, id, id, BOOL, id))objc_msgSend)(delegate, openSel, xmlURL, nil, YES, nil);
        failure = nil;
    });
    if (failure) return @{@"error": failure};
    return @{@"status": @"ok", @"songName": songName, @"durationSeconds": @(duration),
             @"audioFile": audioURL.path, @"message": @"FlexMusic song added to timeline via FCPXML import"};
}

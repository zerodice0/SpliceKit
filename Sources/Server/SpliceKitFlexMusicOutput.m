//
//  SpliceKitFlexMusicOutput.m
//  Renders FlexMusic songs and adds them to the active timeline.
//

#import "SpliceKitFlexMusicInternal.h"

// ---------- 4. flexmusic.renderToFile ----------
NSDictionary *SpliceKit_handleFlexMusicRender(NSDictionary *params) {
    NSString *songUID = params[@"songUID"];
    NSString *handle = params[@"handle"];
    NSNumber *durationSecondsNum = params[@"durationSeconds"];
    NSString *outputPath = params[@"outputPath"];
    NSString *format = params[@"format"] ?: @"m4a";

    if (!songUID && !handle) return @{@"error": @"songUID or handle parameter required"};
    if (!durationSecondsNum) return @{@"error": @"durationSeconds parameter required"};

    double durationSeconds = [durationSecondsNum doubleValue];

    // Generate output path if not provided
    if (!outputPath) {
        NSString *ext = [format isEqualToString:@"wav"] ? @"wav" : @"m4a";
        outputPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"splicekit_flexmusic_%@.%@",
             [[NSUUID UUID] UUIDString], ext]];
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            // Resolve song
            id song = nil;
            if (handle) {
                song = SpliceKit_resolveHandle(handle);
            }
            if (!song && songUID) {
                id library = SpliceKit_getFlexMusicLibrary();
                if (library) {
                    SEL forUIDSel = NSSelectorFromString(@"songForUID:");
                    if ([library respondsToSelector:forUIDSel]) {
                        song = ((id (*)(id, SEL, id))objc_msgSend)(library, forUIDSel, songUID);
                    }
                }
            }
            if (!song) {
                result = @{@"error": @"Song not found"};
                return;
            }

            SpliceKit_CMTime durTime = SpliceKit_cmtimeFromSeconds(durationSeconds);

            // Get rendition
            id rendition = nil;
            SEL rendSel = NSSelectorFromString(@"renditionForDuration:withOptions:");
            id options = nil;
            Class ffFlexObj = objc_getClass("FFAnchoredFlexMusicObject");
            if (ffFlexObj) {
                SEL optSel = NSSelectorFromString(@"optionsForDuration:");
                if ([ffFlexObj respondsToSelector:optSel]) {
                    options = ((id (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(
                        (id)ffFlexObj, optSel, durTime);
                }
            }
            if (!options) options = @{};

            if ([song respondsToSelector:rendSel]) {
                rendition = ((id (*)(id, SEL, SpliceKit_CMTime, id))objc_msgSend)(
                    song, rendSel, durTime, options);
            }
            if (!rendition) {
                SEL rendSel2 = NSSelectorFromString(@"renditionForDuration:");
                if ([song respondsToSelector:rendSel2]) {
                    rendition = ((id (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(
                        song, rendSel2, durTime);
                }
            }
            if (!rendition) {
                result = @{@"error": @"Could not get rendition for export"};
                return;
            }

            // Get AVComposition and AVAudioMix from rendition
            SEL compSel = NSSelectorFromString(@"avCompositionWithAudioMix:includeShortenedOutroFadeOut:");
            id composition = nil;
            id audioMix = nil;

            if ([rendition respondsToSelector:compSel]) {
                // audioMix is passed by reference (AVAudioMix **)
                __unsafe_unretained id mixRef = nil;
                composition = ((id (*)(id, SEL, __unsafe_unretained id *, BOOL))objc_msgSend)(
                    rendition, compSel, &mixRef, YES);
                audioMix = mixRef;
            }

            // Fallback: try avComposition directly
            if (!composition) {
                SEL simpleCompSel = NSSelectorFromString(@"avComposition");
                if ([rendition respondsToSelector:simpleCompSel]) {
                    composition = ((id (*)(id, SEL))objc_msgSend)(rendition, simpleCompSel);
                }
            }

            if (!composition) {
                result = @{@"error": @"Could not get AVComposition from rendition"};
                return;
            }

            // Remove existing file if any
            [[NSFileManager defaultManager] removeItemAtPath:outputPath error:nil];

            // Create AVAssetExportSession
            Class exportClass = objc_getClass("AVAssetExportSession");
            SEL exportInitSel = NSSelectorFromString(@"exportSessionWithAsset:presetName:");
            NSString *preset = @"AVAssetExportPresetAppleM4A";
            if ([format isEqualToString:@"wav"]) {
                preset = @"AVAssetExportPresetPassthrough";
            }

            id exportSession = ((id (*)(id, SEL, id, id))objc_msgSend)(
                (id)exportClass, exportInitSel, composition, preset);
            if (!exportSession) {
                result = @{@"error": @"Could not create AVAssetExportSession"};
                return;
            }

            // Configure export session
            NSURL *outputURL = [NSURL fileURLWithPath:outputPath];
            ((void (*)(id, SEL, id))objc_msgSend)(exportSession,
                @selector(setOutputURL:), outputURL);

            NSString *fileType = [format isEqualToString:@"wav"]
                ? @"com.microsoft.waveform-audio"
                : @"com.apple.m4a-audio";
            ((void (*)(id, SEL, id))objc_msgSend)(exportSession,
                NSSelectorFromString(@"setOutputFileType:"), fileType);

            if (audioMix) {
                ((void (*)(id, SEL, id))objc_msgSend)(exportSession,
                    NSSelectorFromString(@"setAudioMix:"), audioMix);
            }

            // Export synchronously
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL exportOK = NO;
            __block NSString *exportError = nil;

            ((void (*)(id, SEL, void(^)(void)))objc_msgSend)(exportSession,
                NSSelectorFromString(@"exportAsynchronouslyWithCompletionHandler:"),
                ^{
                    NSInteger status = ((NSInteger (*)(id, SEL))objc_msgSend)(
                        exportSession, NSSelectorFromString(@"status"));
                    // AVAssetExportSessionStatusCompleted = 3
                    exportOK = (status == 3);
                    if (!exportOK) {
                        id err = ((id (*)(id, SEL))objc_msgSend)(
                            exportSession, @selector(error));
                        exportError = err ? [err description] : @"Export failed with unknown error";
                    }
                    dispatch_semaphore_signal(sem);
                });

            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));

            if (exportOK) {
                // Get actual file size
                NSDictionary *attrs = [[NSFileManager defaultManager]
                    attributesOfItemAtPath:outputPath error:nil];
                NSNumber *fileSize = attrs[NSFileSize] ?: @0;

                result = @{
                    @"status": @"ok",
                    @"path": outputPath,
                    @"format": format,
                    @"durationSeconds": durationSecondsNum,
                    @"fileSizeBytes": fileSize
                };
            } else {
                result = @{@"error": exportError ?: @"Export timed out"};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to render song"};
}

// ---------- 5. flexmusic.addToTimeline ----------
NSDictionary *SpliceKit_handleFlexMusicAddToTimeline(NSDictionary *params) {
    NSString *songUID = params[@"songUID"];
    NSString *handle = params[@"handle"];
    NSNumber *durationSecondsNum = params[@"durationSeconds"];
    if (!songUID && !handle) return @{@"error": @"songUID or handle parameter required"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            // If no explicit duration, try to get timeline duration
            double durationSeconds = durationSecondsNum ? [durationSecondsNum doubleValue] : 0;

            if (durationSeconds <= 0) {
                id timeline = SpliceKit_getActiveTimelineModule();
                if (timeline) {
                    SEL seqSel = @selector(sequence);
                    if ([timeline respondsToSelector:seqSel]) {
                        id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, seqSel);
                        if (sequence) {
                            SEL durSel = NSSelectorFromString(@"duration");
                            if ([sequence respondsToSelector:durSel]) {
                                SpliceKit_CMTime d = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(
                                    sequence, durSel);
                                durationSeconds = SpliceKit_cmtimeToSeconds(d);
                            }
                        }
                    }
                }
            }

            if (durationSeconds <= 0) {
                durationSeconds = 30.0; // fallback default
            }

            // Resolve song
            id song = nil;
            if (handle) {
                song = SpliceKit_resolveHandle(handle);
            }
            if (!song && songUID) {
                id library = SpliceKit_getFlexMusicLibrary();
                if (library) {
                    SEL forUIDSel = NSSelectorFromString(@"songForUID:");
                    if ([library respondsToSelector:forUIDSel]) {
                        song = ((id (*)(id, SEL, id))objc_msgSend)(library, forUIDSel, songUID);
                    }
                }
            }
            if (!song) {
                result = @{@"error": @"Song not found"};
                return;
            }

            SpliceKit_CMTime durTime = SpliceKit_cmtimeFromSeconds(durationSeconds);

            // Get song name for FCPXML
            NSString *songName = @"FlexMusic";
            SEL nameSel = NSSelectorFromString(@"name");
            if ([song respondsToSelector:nameSel]) {
                id n = ((id (*)(id, SEL))objc_msgSend)(song, nameSel);
                if (n) songName = n;
            }

            // Get rendition and export to temp file
            id rendition = nil;
            id options = @{};
            Class ffFlexObj = objc_getClass("FFAnchoredFlexMusicObject");
            if (ffFlexObj) {
                SEL optSel = NSSelectorFromString(@"optionsForDuration:");
                if ([ffFlexObj respondsToSelector:optSel]) {
                    options = ((id (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(
                        (id)ffFlexObj, optSel, durTime) ?: @{};
                }
            }
            SEL rendSel = NSSelectorFromString(@"renditionForDuration:withOptions:");
            if ([song respondsToSelector:rendSel]) {
                rendition = ((id (*)(id, SEL, SpliceKit_CMTime, id))objc_msgSend)(
                    song, rendSel, durTime, options);
            }
            if (!rendition) {
                SEL rendSel2 = NSSelectorFromString(@"renditionForDuration:");
                if ([song respondsToSelector:rendSel2]) {
                    rendition = ((id (*)(id, SEL, SpliceKit_CMTime))objc_msgSend)(
                        song, rendSel2, durTime);
                }
            }
            if (!rendition) {
                result = @{@"error": @"Could not get rendition for timeline insertion"};
                return;
            }

            // Export to temp file
            NSString *tempPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                [NSString stringWithFormat:@"splicekit_flexmusic_%@.m4a",
                 [[NSUUID UUID] UUIDString]]];

            SEL compSel = NSSelectorFromString(@"avCompositionWithAudioMix:includeShortenedOutroFadeOut:");
            id composition = nil;
            id audioMix = nil;
            if ([rendition respondsToSelector:compSel]) {
                __unsafe_unretained id mixRef = nil;
                composition = ((id (*)(id, SEL, __unsafe_unretained id *, BOOL))objc_msgSend)(
                    rendition, compSel, &mixRef, YES);
                audioMix = mixRef;
            }
            if (!composition) {
                SEL simpleCompSel = NSSelectorFromString(@"avComposition");
                if ([rendition respondsToSelector:simpleCompSel]) {
                    composition = ((id (*)(id, SEL))objc_msgSend)(rendition, simpleCompSel);
                }
            }
            if (!composition) {
                result = @{@"error": @"Could not get AVComposition for export"};
                return;
            }

            [[NSFileManager defaultManager] removeItemAtPath:tempPath error:nil];

            Class exportClass = objc_getClass("AVAssetExportSession");
            SEL exportInitSel = NSSelectorFromString(@"exportSessionWithAsset:presetName:");
            id exportSession = ((id (*)(id, SEL, id, id))objc_msgSend)(
                (id)exportClass, exportInitSel, composition, @"AVAssetExportPresetAppleM4A");
            if (!exportSession) {
                result = @{@"error": @"Could not create export session"};
                return;
            }

            NSURL *outputURL = [NSURL fileURLWithPath:tempPath];
            ((void (*)(id, SEL, id))objc_msgSend)(exportSession,
                @selector(setOutputURL:), outputURL);
            ((void (*)(id, SEL, id))objc_msgSend)(exportSession,
                NSSelectorFromString(@"setOutputFileType:"), @"com.apple.m4a-audio");
            if (audioMix) {
                ((void (*)(id, SEL, id))objc_msgSend)(exportSession,
                    NSSelectorFromString(@"setAudioMix:"), audioMix);
            }

            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL exportOK = NO;
            ((void (*)(id, SEL, void(^)(void)))objc_msgSend)(exportSession,
                NSSelectorFromString(@"exportAsynchronouslyWithCompletionHandler:"),
                ^{
                    NSInteger status = ((NSInteger (*)(id, SEL))objc_msgSend)(
                        exportSession, NSSelectorFromString(@"status"));
                    exportOK = (status == 3);
                    dispatch_semaphore_signal(sem);
                });
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));

            if (!exportOK) {
                result = @{@"error": @"Failed to render song audio for timeline import"};
                return;
            }

            // Import via FCPXML with the rendered audio file
            int durationFrames = (int)(durationSeconds * 24);
            NSString *escapedName = [[songName stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"]
                stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
            escapedName = [escapedName stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];

            NSURL *tempURL = [NSURL fileURLWithPath:tempPath];
            NSString *fmUID = [[[NSUUID UUID] UUIDString] substringToIndex:8];
            NSString *xml = [NSString stringWithFormat:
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
                @"</fcpxml>\n",
                fmUID, fmUID, escapedName, [tempURL absoluteString],
                escapedName, fmUID, fmUID, escapedName, durationFrames];

            // Import the FCPXML
            NSString *xmlPath = [NSTemporaryDirectory()
                stringByAppendingPathComponent:@"splicekit_flexmusic_import.fcpxml"];
            NSData *data = [xml dataUsingEncoding:NSUTF8StringEncoding];
            [data writeToFile:xmlPath atomically:YES];
            NSURL *xmlURL = [NSURL fileURLWithPath:xmlPath];

            id app = ((id (*)(id, SEL))objc_msgSend)(
                objc_getClass("NSApplication"), @selector(sharedApplication));
            id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));

            SEL openSel = NSSelectorFromString(@"openXMLDocumentWithURL:bundleURL:display:sender:");
            if ([delegate respondsToSelector:openSel]) {
                ((void (*)(id, SEL, id, id, BOOL, id))objc_msgSend)(
                    delegate, openSel, xmlURL, nil, YES, nil);
                result = @{
                    @"status": @"ok",
                    @"songName": songName,
                    @"durationSeconds": @(durationSeconds),
                    @"audioFile": tempPath,
                    @"message": @"FlexMusic song added to timeline via FCPXML import"
                };
            } else {
                result = @{@"error": @"PEAppController does not respond to openXMLDocumentWithURL:"};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to add song to timeline"};
}

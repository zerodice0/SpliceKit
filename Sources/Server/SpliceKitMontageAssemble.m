//
//  SpliceKitMontageAssemble.m
//  Writes and imports FCPXML for montage plans.
//

#import "SpliceKitMontageInternal.h"

// ---------- 8. montage.assemble ----------
NSDictionary *SpliceKit_handleMontageAssemble(NSDictionary *params) {
    NSArray *editPlan = params[@"editPlan"];
    NSString *projectName = params[@"projectName"] ?: @"SpliceKit Montage";
    NSString *songFile = params[@"songFile"];

    if (!editPlan || ![editPlan isKindOfClass:[NSArray class]] || editPlan.count == 0) {
        return @{@"error": @"editPlan array parameter required"};
    }

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            // Collect unique media files from clip handles
            NSMutableDictionary *mediaResources = [NSMutableDictionary dictionary];
            NSMutableArray *spineClips = [NSMutableArray array];

            int resourceIndex = 100; // Start at 100 to avoid ID collision with format
            for (NSDictionary *entry in editPlan) {
                NSString *resourceId = nil;
                NSString *mediaURL = entry[@"mediaURL"] ?: @"";
                NSString *clipName = entry[@"clipName"] ?: @"Clip";

                // Deduplicate resources by media URL
                if (mediaURL.length > 0 && mediaResources[mediaURL]) {
                    resourceId = mediaResources[mediaURL][@"id"];
                } else {
                    resourceId = [NSString stringWithFormat:@"r%d", ++resourceIndex];
                    if (mediaURL.length > 0) {
                        mediaResources[mediaURL] = @{@"id": resourceId, @"url": mediaURL};
                    }
                }

                double inSec = [entry[@"inSeconds"] doubleValue];
                double durSec = [entry[@"durationSeconds"] doubleValue];
                double tlStart = [entry[@"timelineStartSeconds"] doubleValue];

                [spineClips addObject:@{
                    @"resourceId": resourceId ?: @"r0",
                    @"name": clipName,
                    @"inSeconds": @(inSec),
                    @"durationSeconds": @(durSec),
                    @"timelineStartSeconds": @(tlStart),
                    @"mediaURL": mediaURL
                }];
            }

            // Build FCPXML 1.14 document (DTD-compliant, modeled after FCP's own export)
            NSString *uid = [[[NSUUID UUID] UUIDString] substringToIndex:8];
            NSString *fmtId = [NSString stringWithFormat:@"fmt_%@", uid];

            NSMutableString *xml = [NSMutableString string];
            [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
            [xml appendString:@"<!DOCTYPE fcpxml>\n\n"];
            [xml appendString:@"<fcpxml version=\"1.14\">\n"];
            [xml appendString:@"    <resources>\n"];
            [xml appendFormat:@"        <format id=\"%@\" name=\"FFVideoFormat1080p24\" "
                                @"frameDuration=\"100/2400s\" width=\"1920\" height=\"1080\"/>\n", fmtId];

            // Assets with media-rep children (required by DTD)
            for (NSString *urlKey in mediaResources) {
                NSDictionary *res = mediaResources[urlKey];
                [xml appendFormat:@"        <asset id=\"%@\" name=\"%@\" hasVideo=\"1\" "
                    @"format=\"%@\" hasAudio=\"1\" videoSources=\"1\" "
                    @"audioSources=\"1\" audioChannels=\"2\" audioRate=\"44100\">\n",
                    res[@"id"], res[@"id"], fmtId];
                [xml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"/>\n",
                    res[@"url"]];
                [xml appendString:@"        </asset>\n"];
            }

            if (songFile.length > 0) {
                NSURL *songURL = [NSURL fileURLWithPath:songFile];
                [xml appendString:@"        <asset id=\"song_audio\" name=\"Music\" "
                    @"hasAudio=\"1\" audioSources=\"1\" audioChannels=\"2\" "
                    @"audioRate=\"44100\">\n"];
                [xml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"/>\n",
                    [songURL absoluteString]];
                [xml appendString:@"        </asset>\n"];
            }

            [xml appendString:@"    </resources>\n"];
            [xml appendString:@"    <library>\n"];
            [xml appendFormat:@"        <event name=\"Montage\">\n"];

            NSString *escapedProject = [[projectName
                stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"]
                stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
            [xml appendFormat:@"            <project name=\"%@\">\n", escapedProject];

            // Calculate total duration
            double totalDuration = 0;
            for (NSDictionary *clip in spineClips) {
                double end = [clip[@"timelineStartSeconds"] doubleValue] +
                             [clip[@"durationSeconds"] doubleValue];
                if (end > totalDuration) totalDuration = end;
            }
            int totalFrames = (int)(totalDuration * 2400 / 100); // 24fps = 100/2400s per frame

            [xml appendFormat:@"                <sequence format=\"%@\" "
                @"duration=\"%d00/2400s\" tcStart=\"0s\" tcFormat=\"NDF\" "
                @"audioLayout=\"stereo\" audioRate=\"48k\">\n", fmtId, totalFrames];
            [xml appendString:@"                    <spine>\n"];

            // Add clips to spine — first clip gets the connected song audio
            int offsetFrames = 0;
            for (NSUInteger i = 0; i < spineClips.count; i++) {
                NSDictionary *clip = spineClips[i];
                double durSec = [clip[@"durationSeconds"] doubleValue];
                double inSec = [clip[@"inSeconds"] doubleValue];

                int durFrames = MAX(1, (int)(durSec * 2400 / 100));
                int inFrames = (int)(inSec * 2400 / 100);

                NSString *name = clip[@"name"];
                NSString *escapedName = [[name stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"]
                    stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
                escapedName = [escapedName stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];

                BOOL hasMedia = [clip[@"mediaURL"] length] > 0;
                BOOL isFirst = (i == 0);
                BOOL needsSongChild = isFirst && songFile.length > 0;

                if (hasMedia) {
                    if (needsSongChild) {
                        // First clip — open tag, add connected song, close tag
                        [xml appendFormat:@"                        <asset-clip ref=\"%@\" "
                            @"name=\"%@\" offset=\"%d00/2400s\" "
                            @"duration=\"%d00/2400s\" start=\"%d00/2400s\">\n",
                            clip[@"resourceId"], escapedName, offsetFrames,
                            durFrames, inFrames];
                        // Connected song audio on lane -1
                        [xml appendFormat:@"                            <asset-clip ref=\"song_audio\" "
                            @"lane=\"-1\" name=\"Music\" offset=\"0s\" "
                            @"duration=\"%d00/2400s\" start=\"0s\"/>\n", totalFrames];
                        [xml appendString:@"                        </asset-clip>\n"];
                    } else {
                        [xml appendFormat:@"                        <asset-clip ref=\"%@\" "
                            @"name=\"%@\" offset=\"%d00/2400s\" "
                            @"duration=\"%d00/2400s\" start=\"%d00/2400s\"/>\n",
                            clip[@"resourceId"], escapedName, offsetFrames,
                            durFrames, inFrames];
                    }
                } else {
                    if (needsSongChild) {
                        [xml appendFormat:@"                        <gap name=\"%@\" "
                            @"offset=\"%d00/2400s\" duration=\"%d00/2400s\">\n",
                            escapedName, offsetFrames, durFrames];
                        [xml appendFormat:@"                            <asset-clip ref=\"song_audio\" "
                            @"lane=\"-1\" name=\"Music\" offset=\"0s\" "
                            @"duration=\"%d00/2400s\" start=\"0s\"/>\n", totalFrames];
                        [xml appendString:@"                        </gap>\n"];
                    } else {
                        [xml appendFormat:@"                        <gap name=\"%@\" "
                            @"offset=\"%d00/2400s\" duration=\"%d00/2400s\"/>\n",
                            escapedName, offsetFrames, durFrames];
                    }
                }

                offsetFrames += durFrames;
            }

            [xml appendString:@"                    </spine>\n"];
            [xml appendString:@"                </sequence>\n"];
            [xml appendString:@"            </project>\n"];
            [xml appendString:@"        </event>\n"];
            [xml appendString:@"    </library>\n"];
            [xml appendString:@"</fcpxml>\n"];

            // Write and import FCPXML
            NSString *xmlPath = [NSTemporaryDirectory()
                stringByAppendingPathComponent:@"splicekit_montage.fcpxml"];
            NSData *data = [xml dataUsingEncoding:NSUTF8StringEncoding];
            [data writeToFile:xmlPath atomically:YES];
            NSURL *xmlURL = [NSURL fileURLWithPath:xmlPath];

            // Set result immediately, then dispatch import async (it can show modal progress)
            result = @{
                @"status": @"ok",
                @"projectName": projectName,
                @"clipCount": @(spineClips.count),
                @"totalDurationSeconds": @(totalDuration),
                @"hasSongAudio": @(songFile.length > 0),
                @"fcpxmlPath": xmlPath,
                @"message": @"Montage FCPXML written. Importing..."
            };

            // Import asynchronously on the next run loop iteration
            NSURL *importURL = [xmlURL copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                id app = ((id (*)(id, SEL))objc_msgSend)(
                    objc_getClass("NSApplication"), @selector(sharedApplication));
                id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
                SEL openSel = NSSelectorFromString(@"openXMLDocumentWithURL:bundleURL:display:sender:");
                if ([delegate respondsToSelector:openSel]) {
                    ((void (*)(id, SEL, id, id, BOOL, id))objc_msgSend)(
                        delegate, openSel, importURL, nil, YES, nil);
                }
            });
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to assemble montage"};
}

static BOOL SpliceKit_renderAutomaticMontageSong(id rendition, NSString *__strong *tempSongPathOut) {
    // Step 4: Render song to temp file
    NSString *tempSongPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"splicekit_montage_song_%@.m4a",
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
        if ([rendition respondsToSelector:simpleCompSel])
            composition = ((id (*)(id, SEL))objc_msgSend)(rendition, simpleCompSel);
    }

    BOOL songRendered = NO;
    if (composition) {
        [[NSFileManager defaultManager] removeItemAtPath:tempSongPath error:nil];
        Class exportClass = objc_getClass("AVAssetExportSession");
        SEL exportInitSel = NSSelectorFromString(@"exportSessionWithAsset:presetName:");
        id exportSession = ((id (*)(id, SEL, id, id))objc_msgSend)(
            (id)exportClass, exportInitSel, composition, @"AVAssetExportPresetAppleM4A");
        if (exportSession) {
            NSURL *outURL = [NSURL fileURLWithPath:tempSongPath];
            ((void (*)(id, SEL, id))objc_msgSend)(exportSession,
                @selector(setOutputURL:), outURL);
            ((void (*)(id, SEL, id))objc_msgSend)(exportSession,
                NSSelectorFromString(@"setOutputFileType:"), @"com.apple.m4a-audio");
            if (audioMix) {
                ((void (*)(id, SEL, id))objc_msgSend)(exportSession,
                    NSSelectorFromString(@"setAudioMix:"), audioMix);
            }
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL expOK = NO;
            ((void (*)(id, SEL, void(^)(void)))objc_msgSend)(exportSession,
                NSSelectorFromString(@"exportAsynchronouslyWithCompletionHandler:"),
                ^{
                    NSInteger status = ((NSInteger (*)(id, SEL))objc_msgSend)(
                        exportSession, NSSelectorFromString(@"status"));
                    expOK = (status == 3);
                    dispatch_semaphore_signal(sem);
                });
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
            songRendered = expOK;
        }
    }

    *tempSongPathOut = tempSongPath;
    return songRendered;
}

void SpliceKit_writeAutomaticMontage(const SpliceKit_AutoMontage *montage, NSDictionary *__strong *result) {
    NSString *style = montage->style;
    NSString *projectName = montage->projectName;
    double montageDuration = montage->montageDuration;
    NSArray *sortedCuts = montage->sortedCuts;
    NSMutableArray *editPlan = montage->editPlan;
    NSString *tempSongPath = nil;
    BOOL songRendered = SpliceKit_renderAutomaticMontageSong(montage->rendition, &tempSongPath);

    // Step 5: Assemble montage via FCPXML
    NSMutableDictionary *mediaResources = [NSMutableDictionary dictionary];
    NSMutableArray *spineClips = [NSMutableArray array];
    int resIdx = 100;

    for (NSDictionary *entry in editPlan) {
        NSString *clipHandle = entry[@"clipHandle"];
        id clip = clipHandle ? SpliceKit_resolveHandle(clipHandle) : nil;
        NSString *mediaURL = @"";

        if (clip) {
            NSString *resolved = SpliceKit_getMediaURLForClip(clip);
            if (resolved) mediaURL = resolved;
        }

        NSString *resId = nil;
        if (mediaURL.length > 0 && mediaResources[mediaURL]) {
            resId = mediaResources[mediaURL][@"id"];
        } else if (mediaURL.length > 0) {
            resId = [NSString stringWithFormat:@"r%d", ++resIdx];
            mediaResources[mediaURL] = @{@"id": resId, @"url": mediaURL};
        }

        [spineClips addObject:@{
            @"resourceId": resId ?: @"r0",
            @"name": entry[@"clipName"] ?: @"Clip",
            @"inSeconds": entry[@"inSeconds"] ?: @0,
            @"durationSeconds": entry[@"durationSeconds"] ?: @0,
            @"timelineStartSeconds": entry[@"timelineStartSeconds"] ?: @0,
            @"mediaURL": mediaURL
        }];
    }

    // Build DTD-compliant FCPXML 1.14
    NSString *uid = [[[NSUUID UUID] UUIDString] substringToIndex:8];
    NSString *fmtId = [NSString stringWithFormat:@"fmt_%@", uid];

    NSMutableString *xml = [NSMutableString string];
    [xml appendString:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"];
    [xml appendString:@"<!DOCTYPE fcpxml>\n\n"];
    [xml appendString:@"<fcpxml version=\"1.14\">\n"];
    [xml appendString:@"    <resources>\n"];
    [xml appendFormat:@"        <format id=\"%@\" name=\"FFVideoFormat1080p24\" "
                        @"frameDuration=\"100/2400s\" width=\"1920\" height=\"1080\"/>\n", fmtId];
    for (NSString *urlKey in mediaResources) {
        NSDictionary *res = mediaResources[urlKey];
        [xml appendFormat:@"        <asset id=\"%@\" name=\"%@\" hasVideo=\"1\" "
            @"format=\"%@\" hasAudio=\"1\" videoSources=\"1\" "
            @"audioSources=\"1\" audioChannels=\"2\" audioRate=\"44100\">\n",
            res[@"id"], res[@"id"], fmtId];
        [xml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"/>\n",
            res[@"url"]];
        [xml appendString:@"        </asset>\n"];
    }
    if (songRendered) {
        NSURL *songURL = [NSURL fileURLWithPath:tempSongPath];
        [xml appendString:@"        <asset id=\"song_audio\" name=\"Music\" "
            @"hasAudio=\"1\" audioSources=\"1\" audioChannels=\"2\" "
            @"audioRate=\"44100\">\n"];
        [xml appendFormat:@"            <media-rep kind=\"original-media\" src=\"%@\"/>\n",
            [songURL absoluteString]];
        [xml appendString:@"        </asset>\n"];
    }
    [xml appendString:@"    </resources>\n"];

    int totalFrames = (int)(montageDuration * 2400 / 100);
    NSString *escapedProject = [[projectName
        stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"]
        stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];

    [xml appendString:@"    <library>\n"];
    [xml appendFormat:@"        <event name=\"Montage\">\n"];
    [xml appendFormat:@"            <project name=\"%@\">\n", escapedProject];
    [xml appendFormat:@"                <sequence format=\"%@\" "
        @"duration=\"%d00/2400s\" tcStart=\"0s\" tcFormat=\"NDF\" "
        @"audioLayout=\"stereo\" audioRate=\"48k\">\n", fmtId, totalFrames];
    [xml appendString:@"                    <spine>\n"];

    int offsetFrames = 0;
    for (NSUInteger i = 0; i < spineClips.count; i++) {
        NSDictionary *sc = spineClips[i];
        double dur = [sc[@"durationSeconds"] doubleValue];
        double inSec = [sc[@"inSeconds"] doubleValue];

        int durFrames = MAX(1, (int)(dur * 2400 / 100));
        int inFrames = (int)(inSec * 2400 / 100);
        NSString *name = sc[@"name"];
        NSString *escaped = [[name stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"]
            stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
        escaped = [escaped stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];

        BOOL hasMedia = [sc[@"mediaURL"] length] > 0;
        BOOL needsSong = (i == 0) && songRendered;

        if (hasMedia) {
            if (needsSong) {
                [xml appendFormat:@"                        <asset-clip ref=\"%@\" "
                    @"name=\"%@\" offset=\"%d00/2400s\" "
                    @"duration=\"%d00/2400s\" start=\"%d00/2400s\">\n",
                    sc[@"resourceId"], escaped, offsetFrames, durFrames, inFrames];
                [xml appendFormat:@"                            <asset-clip ref=\"song_audio\" "
                    @"lane=\"-1\" name=\"Music\" offset=\"0s\" "
                    @"duration=\"%d00/2400s\" start=\"0s\"/>\n", totalFrames];
                [xml appendString:@"                        </asset-clip>\n"];
            } else {
                [xml appendFormat:@"                        <asset-clip ref=\"%@\" "
                    @"name=\"%@\" offset=\"%d00/2400s\" "
                    @"duration=\"%d00/2400s\" start=\"%d00/2400s\"/>\n",
                    sc[@"resourceId"], escaped, offsetFrames, durFrames, inFrames];
            }
        } else {
            if (needsSong) {
                [xml appendFormat:@"                        <gap name=\"%@\" "
                    @"offset=\"%d00/2400s\" duration=\"%d00/2400s\">\n",
                    escaped, offsetFrames, durFrames];
                [xml appendFormat:@"                            <asset-clip ref=\"song_audio\" "
                    @"lane=\"-1\" name=\"Music\" offset=\"0s\" "
                    @"duration=\"%d00/2400s\" start=\"0s\"/>\n", totalFrames];
                [xml appendString:@"                        </gap>\n"];
            } else {
                [xml appendFormat:@"                        <gap name=\"%@\" "
                    @"offset=\"%d00/2400s\" duration=\"%d00/2400s\"/>\n",
                    escaped, offsetFrames, durFrames];
            }
        }
        offsetFrames += durFrames;
    }

    [xml appendString:@"                    </spine>\n"];
    [xml appendString:@"                </sequence>\n"];
    [xml appendString:@"            </project>\n"];
    [xml appendString:@"        </event>\n"];
    [xml appendString:@"    </library>\n"];
    [xml appendString:@"</fcpxml>\n"];

    NSString *xmlPath = [NSTemporaryDirectory()
        stringByAppendingPathComponent:@"splicekit_montage_auto.fcpxml"];
    NSData *data = [xml dataUsingEncoding:NSUTF8StringEncoding];
    [data writeToFile:xmlPath atomically:YES];
    NSURL *xmlURL = [NSURL fileURLWithPath:xmlPath];

    *result = @{
        @"status": @"ok",
        @"projectName": projectName,
        @"clipCount": @(spineClips.count),
        @"totalDurationSeconds": @(montageDuration),
        @"songRendered": @(songRendered),
        @"style": style,
        @"cutPoints": @(sortedCuts.count),
        @"fcpxmlPath": xmlPath,
        @"message": @"Auto montage FCPXML written. Importing..."
    };

    NSURL *importURL = [xmlURL copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        id app = ((id (*)(id, SEL))objc_msgSend)(
            objc_getClass("NSApplication"), @selector(sharedApplication));
        id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
        SEL openSel = NSSelectorFromString(@"openXMLDocumentWithURL:bundleURL:display:sender:");
        if ([delegate respondsToSelector:openSel]) {
            ((void (*)(id, SEL, id, id, BOOL, id))objc_msgSend)(
                delegate, openSel, importURL, nil, YES, nil);
        }
    });
}

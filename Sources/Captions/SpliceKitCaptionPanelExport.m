//
//  SpliceKitCaptionPanelExport.m
//  Resolves timeline timing and FCPXML text styles and exports captions as SRT or plain text.
//

#import "SpliceKitCaptionPanelInternal.h"

@implementation SpliceKitCaptionPanel (Export)

#pragma mark - FCPXML Generation
- (void)detectTimelineProperties {
    // Detect frame rate and resolution from the active timeline
    id timelineModule = SpliceKit_getActiveTimelineModule();
    if (!timelineModule) {
        SpliceKit_log(@"[Captions] detectTimelineProperties: no active timeline module");
        return;
    }

    SEL seqSel = NSSelectorFromString(@"sequence");
    id sequence = ((id (*)(id, SEL))objc_msgSend)(timelineModule, seqSel);
    if (!sequence) {
        SpliceKit_log(@"[Captions] detectTimelineProperties: no sequence");
        return;
    }

    // Frame duration — CMTime is a 24-byte struct (value:8 + timescale:4 + flags:4 + epoch:8)
    // ARM64: returned by value from objc_msgSend
    // x86_64: returned via pointer (objc_msgSend_stret) for structs > 16 bytes
    SEL fdSel = NSSelectorFromString(@"sequenceFrameDuration");
    if ([timelineModule respondsToSelector:fdSel]) {
        @try {
            typedef struct { int64_t value; int32_t timescale; uint32_t flags; int64_t epoch; } CMTimeStruct;
#if defined(__arm64__)
            CMTimeStruct fd = ((CMTimeStruct (*)(id, SEL))objc_msgSend)(timelineModule, fdSel);
#else
            CMTimeStruct fd;
            ((void (*)(CMTimeStruct *, id, SEL))objc_msgSend_stret)(&fd, timelineModule, fdSel);
#endif
            SpliceKit_log(@"[Captions] Frame duration: %lld/%d", fd.value, fd.timescale);
            if (fd.timescale > 0 && fd.value > 0) {
                self.fdNum = (int)fd.value;
                self.fdDen = fd.timescale;
                self.frameRate = (double)fd.timescale / fd.value;
            }
        } @catch (NSException *e) {
            SpliceKit_log(@"[Captions] Exception getting frame duration: %@", e.reason);
        }
    }

    // NSSize is returned in registers on both architectures.
    SEL resSel = NSSelectorFromString(@"renderSize");
    if ([sequence respondsToSelector:resSel]) {
        @try {
            NSSize size = ((NSSize (*)(id, SEL))objc_msgSend)(sequence, resSel);
            SpliceKit_log(@"[Captions] Render size: %.0f x %.0f", size.width, size.height);
            if (size.width > 0 && size.height > 0) {
                self.videoWidth = (int)size.width;
                self.videoHeight = (int)size.height;
            }
        } @catch (NSException *e) {
            SpliceKit_log(@"[Captions] Exception getting render size: %@", e.reason);
        }
    }

    SpliceKit_log(@"[Captions] Timeline: %dx%d @ %.2f fps (fd=%d/%d)",
                  self.videoWidth, self.videoHeight, self.frameRate, self.fdNum, self.fdDen);
}

long long SpliceKitCaption_durationFrames(double seconds, int fdNum, int fdDen) {
    if (seconds <= 0) return 0;
    return MAX((long long)round(seconds * fdDen / fdNum), 1LL);
}

NSString *SpliceKitCaption_durRational(double seconds, int fdNum, int fdDen) {
    long long frames = SpliceKitCaption_durationFrames(seconds, fdNum, fdDen);
    if (frames == 0) return @"0s";
    return [NSString stringWithFormat:@"%lld/%ds", frames * fdNum, fdDen];
}

long long SpliceKitCaption_frameCountForSeconds(double seconds, int fdNum, int fdDen, BOOL allowZero) {
    int safeFdNum = MAX(fdNum, 1);
    int safeFdDen = MAX(fdDen, 1);
    long long frames = (long long)llround(seconds * safeFdDen / safeFdNum);
    if (!allowZero && seconds > 0 && frames <= 0) frames = 1;
    if (frames < 0) frames = 0;
    return frames;
}

#pragma mark - SRT / TXT Export
static NSString *SpliceKitCaption_srtTimestamp(double seconds) {
    int h = (int)(seconds / 3600);
    int m = (int)(fmod(seconds, 3600) / 60);
    int s = (int)fmod(seconds, 60);
    int ms = (int)((seconds - floor(seconds)) * 1000);
    return [NSString stringWithFormat:@"%02d:%02d:%02d,%03d", h, m, s, ms];
}

- (NSDictionary *)exportToPath:(NSString *)outputPath isSRT:(BOOL)isSRT {
    __block NSArray<SpliceKitCaptionSegment *> *segments = nil;
    __block BOOL allCaps = NO;
    SpliceKit_executeOnMainThread(^{
        [self ensurePersistedStateLoaded];
        segments = self.captionSegments;
        allCaps = self.style.allCaps;
    });
    if (!segments) return @{@"error": @"Final Cut Pro did not read the captions"};
    if (segments.count == 0) return @{@"error": @"No segments to export — transcribe first"};

    NSMutableString *output = [NSMutableString string];
    NSCharacterSet *whitespace = isSRT ? [NSCharacterSet whitespaceAndNewlineCharacterSet] : nil;
    NSUInteger index = 1;
    for (SpliceKitCaptionSegment *segment in segments) {
        NSString *text = allCaps ? segment.text.uppercaseString : segment.text;
        if (isSRT) {
            text = [text stringByTrimmingCharactersInSet:whitespace];
            if (text.length == 0) continue;
            [output appendFormat:@"%lu\n%@ --> %@\n%@\n\n", (unsigned long)index++,
                SpliceKitCaption_srtTimestamp(segment.startTime), SpliceKitCaption_srtTimestamp(segment.endTime), text];
        } else {
            [output appendFormat:@"%@\n", text];
        }
    }

    NSError *error = nil;
    if (![output writeToFile:outputPath atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
        return @{@"error": [NSString stringWithFormat:@"Write failed: %@", error.localizedDescription ?: @"unknown error"]};
    }
    return @{@"status": @"ok", @"path": outputPath, @"segmentCount": @(segments.count)};
}

- (NSDictionary *)exportSRT:(NSString *)outputPath { return [self exportToPath:outputPath isSRT:YES]; }
- (NSDictionary *)exportTXT:(NSString *)outputPath { return [self exportToPath:outputPath isSRT:NO]; }

@end

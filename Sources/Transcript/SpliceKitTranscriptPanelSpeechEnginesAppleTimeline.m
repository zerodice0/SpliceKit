//
//  SpliceKitTranscriptPanelSpeechEnginesAppleTimeline.m
//  Collects and transcribes timeline clips sequentially with Apple Speech.
//

#import "SpliceKitTranscriptPanelInternal.h"

@implementation SpliceKitTranscriptPanel (SpeechEngineAppleTimeline)

#pragma mark - Apple Speech Transcription (SFSpeechRecognizer fallback)
- (void)performAppleSpeechTranscriptionForJob:(NSObject *)job speakers:(BOOL)speakers {
    SpliceKit_log(@"[Transcript] Using Apple Speech engine (SFSpeechRecognizer)");
    NSDate *diagStartTime = [NSDate date];
    SpliceKitTranscriptDiag_logAppleSpeechState();

    __block NSArray *clips = nil;
    __block double totalDuration = 0;
    __block NSString *timelineError = @"No media clips found on timeline.";

    SpliceKit_executeOnMainThread(^{
        if (self.transcriptionJob != job) return;
        @try {
            id timeline = [self getActiveTimelineModule];
            if (!timeline) {
                timelineError = @"No active timeline. Open a project first.";
                return;
            }

            // Detect frame rate
            if ([timeline respondsToSelector:@selector(sequenceFrameDuration)]) {
                SpliceKitTranscript_CMTime fd = ((SpliceKitTranscript_CMTime (*)(id, SEL))STRET_MSG)(
                    timeline, @selector(sequenceFrameDuration));
                if (fd.timescale > 0 && fd.value > 0) {
                    self.frameRate = (double)fd.timescale / fd.value;
                }
            }

            id sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            if (sequence != self.transcriptionSequence) {
                timelineError = @"Project changed during transcription.";
                return;
            }
            id primaryObj = [sequence respondsToSelector:@selector(primaryObject)]
                ? ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject))
                : nil;

            NSString *collectError = nil;
            clips = [self collectClipInfosForSequence:sequence
                                         primaryObject:primaryObj
                                          errorMessage:&collectError];
            if (!clips) {
                timelineError = collectError ?: @"No items on timeline.";
                return;
            }

            for (NSDictionary *clipInfo in clips) {
                double clipEnd = [clipInfo[@"timelineStart"] doubleValue] + [clipInfo[@"duration"] doubleValue];
                if (clipEnd > totalDuration) totalDuration = clipEnd;
            }

        } @catch (NSException *e) {
            timelineError = [NSString stringWithFormat:@"Error reading timeline: %@", e.reason];
        }
    });

    if (clips.count == 0) {
        [self failTranscriptionForJob:job error:timelineError];
        return;
    }

    SpliceKit_log(@"[Transcript] Found %lu clips, total duration: %.2fs", (unsigned long)clips.count, totalDuration);
    SpliceKitTranscriptDiag_logClipInfos(clips, @"Apple Speech");

    NSMutableArray *transcribableClips = [NSMutableArray array];
    for (NSDictionary *clipInfo in clips) {
        if (clipInfo[@"mediaURL"]) {
            [transcribableClips addObject:clipInfo];
        }
    }

    if (transcribableClips.count == 0) {
        [self failTranscriptionForJob:job error:@"Could not find source media files for any clips. Try providing a file path directly."];
        return;
    }

    [self enqueueTranscriptionUpdateForJob:job update:^{
        self.totalTranscriptions = transcribableClips.count;
        [self updateStatusUI:[NSString stringWithFormat:@"Transcribing clip 1/%lu...",
            (unsigned long)self.totalTranscriptions]];
        self.progressBar.hidden = NO;
        self.progressBar.indeterminate = NO;
        self.progressBar.doubleValue = 0;
    }];

    [self transcribeClipsSequentially:transcribableClips index:0 speakers:speakers job:job completion:^{
        [self finishTranscriptionForJob:job words:nil engineName:@"Apple Speech"
                               startTime:diagStartTime clipCount:transcribableClips.count];
    }];
}

- (void)transcribeClipsSequentially:(NSArray *)clips index:(NSUInteger)idx speakers:(BOOL)speakers
                              job:(NSObject *)job completion:(dispatch_block_t)completion {
    if (idx >= clips.count) {
        completion();
        return;
    }

    NSDictionary *clipInfo = clips[idx];
    NSURL *mediaURL = clipInfo[@"mediaURL"];
    double timelineStart = [clipInfo[@"timelineStart"] doubleValue];
    double trimStart = [clipInfo[@"trimStart"] doubleValue];
    double mediaOrigin = [clipInfo[@"mediaOrigin"] doubleValue];
    double clipDuration = [clipInfo[@"duration"] doubleValue];
    NSString *clipHandle = clipInfo[@"handle"];

    // Convert trimStart from FCP timecode space to file-relative for Apple Speech
    double fileRelativeTrimStart = trimStart - mediaOrigin;

    [self transcribeAudioFile:mediaURL
                timelineStart:timelineStart
                    trimStart:fileRelativeTrimStart
                 trimDuration:clipDuration
                   clipHandle:clipHandle
                     speakers:speakers
                          job:job
                   completion:^(NSArray<SpliceKitTranscriptWord *> *words, NSError *error) {
        if (error) {
            SpliceKit_log(@"[Transcript] Transcription error for %@: %@", mediaURL.lastPathComponent, error);
            // Surface permission errors — FCP's process can't get speech authorization
            // since it has no NSSpeechRecognitionUsageDescription in its Info.plist
            NSString *errDesc = error.localizedDescription ?: @"";
            if ([errDesc containsString:@"permission"] || [errDesc containsString:@"denied"] ||
                [errDesc containsString:@"not authorized"] || error.code == 4 /* kAFAssistantErrorDomain denied */) {
                [self failTranscriptionForJob:job error:@"Apple Speech denied — FCP can't request speech permission. "
                                                        "Use Parakeet or FCP Native engine instead."];
                return;
            }
        } else {
            // Apple Speech returns file-relative timestamps, but sourceMediaTime and
            // sourceMediaOffset must be in FCP's timecode coordinate space for
            // resyncTimestampsFromTimeline to match words back to clips after edits.
            if (mediaOrigin != 0) {
                for (SpliceKitTranscriptWord *word in words) {
                    word.sourceMediaTime += mediaOrigin;
                    word.sourceMediaOffset = trimStart; // original FCP trimStart
                }
            }
            SpliceKit_log(@"[Transcript] Transcribed %lu words from %@",
                          (unsigned long)words.count, mediaURL.lastPathComponent);
        }

        [self enqueueTranscriptionUpdateForJob:job update:^{
            if (words.count) {
                @synchronized (self.mutableWords) {
                    [self.mutableWords addObjectsFromArray:words];
                }
            }
            self.completedTranscriptions = idx + 1;
            self.progressBar.doubleValue = (double)self.completedTranscriptions / self.totalTranscriptions;

            if (self.completedTranscriptions < self.totalTranscriptions) {
                [self updateStatusUI:[NSString stringWithFormat:@"Transcribing clip %lu/%lu (%lu words so far)...",
                    (unsigned long)(self.completedTranscriptions + 1),
                    (unsigned long)self.totalTranscriptions,
                    (unsigned long)self.mutableWords.count]];
            } else {
                [self updateStatusUI:[NSString stringWithFormat:@"Processing %lu words...",
                    (unsigned long)self.mutableWords.count]];
            }

            // Only start another clip after checking that this job is still current.
            [self runTranscriptionWorkForJob:job work:^{
                [self transcribeClipsSequentially:clips index:idx + 1 speakers:speakers job:job completion:completion];
            }];
        }];
    }];
}

@end

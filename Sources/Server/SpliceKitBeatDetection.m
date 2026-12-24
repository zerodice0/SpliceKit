//
//  SpliceKitBeatDetection.m
//  Returns precomputed beats and resolves original clip media URLs.
//

#import "SpliceKitBeatDetectionInternal.h"
#import <stdatomic.h>

#pragma mark - Beat Detection (Any Audio File)

// Beat detection using AVFoundation spectral analysis.
// Reads any audio file (MP3, WAV, M4A, etc.) and detects beats, bars, tempo.
// Beat detection cannot run inside FCP's process (AVFoundation/popen deadlock in hardened runtime).
// The MCP server runs the beat-detector tool directly as an external process.
// This RPC endpoint accepts pre-computed beat data for passthrough.
NSDictionary *SpliceKit_handleBeatsDetect(NSDictionary *params) {
    // If called with pre-computed data (from MCP), just pass it through
    if (params[@"beats"] && params[@"bars"] && params[@"bpm"]) {
        return params; // Already has beat data
    }

    return @{@"error": @"Beat detection must run via the MCP server (detect_beats tool). "
             @"FCP's hardened runtime prevents audio file access from in-process code. "
             @"Use the detect_beats() MCP tool which runs the beat-detector externally."};
}

static BOOL SpliceKit_mediaLookupCancelled(const atomic_bool *cancelled) {
    return atomic_load_explicit(cancelled, memory_order_relaxed);
}

static id SpliceKit_mediaLookupValue(id object, SEL selector, const atomic_bool *cancelled) {
    if (SpliceKit_mediaLookupCancelled(cancelled) || ![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static NSURL *SpliceKit_mediaLookupURL(id value) {
    return [value isKindOfClass:[NSURL class]] ? value : nil;
}

static id SpliceKit_clipMediaChild(id clip, const atomic_bool *cancelled) {
    id contained = SpliceKit_mediaLookupValue(clip, @selector(containedItems), cancelled);
    for (id child in SpliceKit_mixerArrayFromContainer(contained)) {
        if (SpliceKit_mediaLookupCancelled(cancelled)) return nil;
        NSString *className = NSStringFromClass([child class]);
        if ([className containsString:@"MediaComponent"] || [className containsString:@"Asset"] ||
            [className containsString:@"Clip"]) return child;
    }
    return nil;
}

static NSURL *SpliceKit_mediaRepURL(id rep, const atomic_bool *cancelled) {
    NSURL *url = SpliceKit_mediaLookupURL(SpliceKit_mediaLookupValue(rep, @selector(fileURL), cancelled));
    if (url) return url;
    id urls = SpliceKit_mediaLookupValue(rep, @selector(fileURLs), cancelled);
    return [urls isKindOfClass:[NSArray class]] ? SpliceKit_mediaLookupURL([urls firstObject]) : nil;
}

static NSURL *SpliceKit_readClipMediaURL(id clip, const atomic_bool *cancelled) {
    id mediaClip = SpliceKit_mediaLookupValue(clip, @selector(primaryObject), cancelled) ?: clip;
    mediaClip = SpliceKit_clipMediaChild(clip, cancelled) ?: mediaClip;
    mediaClip = SpliceKit_clipMediaChild(mediaClip, cancelled) ?: mediaClip;

    SEL originalURL = @selector(originalMediaURL);
    NSURL *url = SpliceKit_mediaLookupURL(SpliceKit_mediaLookupValue(mediaClip, originalURL, cancelled));
    if (url) return url;

    id media = SpliceKit_mediaLookupValue(mediaClip, @selector(media), cancelled);
    url = SpliceKit_mediaLookupURL(SpliceKit_mediaLookupValue(media, originalURL, cancelled));
    if (url) return url;
    url = SpliceKit_mediaRepURL(SpliceKit_mediaLookupValue(media, @selector(originalMediaRep), cancelled), cancelled);
    if (url) return url;
    url = SpliceKit_mediaRepURL(SpliceKit_mediaLookupValue(media, @selector(currentRep), cancelled), cancelled);
    if (url) return url;

    id ref = SpliceKit_mediaLookupValue(mediaClip, @selector(assetMediaReference), cancelled);
    url = SpliceKit_mediaLookupURL(SpliceKit_mediaLookupValue(ref, @selector(resolvedURL), cancelled));
    if (url) return url;

    if (!SpliceKit_mediaLookupCancelled(cancelled)) {
        @try {
            url = SpliceKit_mediaLookupURL([mediaClip valueForKeyPath:@"media.fileURL"]);
        } @catch (NSException *e) {}
    }
    if (!url && !SpliceKit_mediaLookupCancelled(cancelled)) {
        @try {
            url = SpliceKit_mediaLookupURL([mediaClip valueForKeyPath:@"clipInPlace.asset.originalMediaURL"]);
        } @catch (NSException *e) {}
    }
    return url;
}

// Media-rep getters can block; keep them off main and bound outstanding lookups.
NSString *SpliceKit_getMediaURLForClipWithTimeoutStatus(id clip, BOOL *timedOut) {
    if (timedOut) *timedOut = NO;
    if (!clip) return nil;

    static dispatch_semaphore_t slots;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ slots = dispatch_semaphore_create(4); });
    if (dispatch_semaphore_wait(slots, DISPATCH_TIME_NOW) != 0) {
        if (timedOut) *timedOut = YES;
        return nil;
    }

    __block atomic_bool cancelled = NO;
    __block NSString *result = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            if (SpliceKit_mediaLookupCancelled(&cancelled)) return;
            id lock = SpliceKit_editModelLock(clip);
            if (![lock respondsToSelector:@selector(_readLock)] ||
                ![lock respondsToSelector:@selector(_readUnlock)] ||
                SpliceKit_mediaLookupCancelled(&cancelled)) return;
            ((void (*)(id, SEL))objc_msgSend)(lock, @selector(_readLock));
            @try {
                if (!SpliceKit_mediaLookupCancelled(&cancelled)) {
                    result = SpliceKit_readClipMediaURL(clip, &cancelled).absoluteString;
                }
            } @finally {
                ((void (*)(id, SEL))objc_msgSend)(lock, @selector(_readUnlock));
            }
        } @catch (NSException *e) {
            SpliceKit_log(@"Could not read clip media URL: %@", e.reason);
        } @finally {
            dispatch_semaphore_signal(slots);
            dispatch_semaphore_signal(done);
        }
    });

    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0) {
        atomic_store_explicit(&cancelled, YES, memory_order_relaxed);
        if (timedOut) *timedOut = YES;
        return nil;
    }
    return result;
}

NSString *SpliceKit_getMediaURLForClip(id clip) {
    return SpliceKit_getMediaURLForClipWithTimeoutStatus(clip, NULL);
}

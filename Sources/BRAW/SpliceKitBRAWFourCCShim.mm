//
//  SpliceKitBRAWFourCCShim.mm
//  Creates shims for BRAW clips that AVFoundation cannot read directly.
//

#import "SpliceKitBRAWInternal.h"
#include <cerrno>
#include <copyfile.h>
#include <fcntl.h>
#include <unistd.h>

#if SPLICEKIT_HAS_BRAW_SDK

// MARK: - fourcc shim (patch unsupported BRAW fourccs so AVFoundation exposes the video track)

// AVFoundation's MOV parser only exposes a video track if it recognizes the
// sample-description fourcc as a known video codec. braw/brxq/brst slip through;
// brvn and other newer variants get silently dropped. To work around this we
// patch a clone (or a cached copy) and hand it to AVAsset. Decode still runs
// against the original file via our host SDK path.
static NSMutableDictionary<NSString *, NSString *> *SpliceKitBRAWShimCloneToOriginal() {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

struct SpliceKitBRAWTemporaryShim {
    NSString *path { nil };
    ~SpliceKitBRAWTemporaryShim() {
        if (path) unlink(path.fileSystemRepresentation);
    }
};

static bool SpliceKitBRAWWriteShimBytes(FILE *file, uint64_t offset, const void *bytes, size_t size) {
    return fseeko(file, (off_t)offset, SEEK_SET) == 0 && fwrite(bytes, 1, size, file) == size;
}

static NSString *SpliceKitBRAWShimDirectory() {
    static NSString *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        NSString *base = paths.firstObject ?: NSTemporaryDirectory();
        dir = [[base stringByAppendingPathComponent:@"SpliceKitBRAWShims"] copy];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
    });
    return dir;
}

// original-path → (scale, width, height) picked at shim-creation time. The
// decoder consults this to request the same SDK scale the shim advertised,
// so source dims equal destination dims in the Metal blit.
static NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *sSpliceKitBRAWDownscaleMap = nil;
static std::mutex sSpliceKitBRAWDownscaleMapMutex;

static void SpliceKitBRAWRecordPathScale(NSString *path,
                                         BlackmagicRawResolutionScale scale,
                                         uint32_t w, uint32_t h) {
    if (path.length == 0) return;
    std::lock_guard<std::mutex> lock(sSpliceKitBRAWDownscaleMapMutex);
    if (!sSpliceKitBRAWDownscaleMap) sSpliceKitBRAWDownscaleMap = [NSMutableDictionary new];
    sSpliceKitBRAWDownscaleMap[path] = @[@((int)scale), @(w), @(h)];
}

BOOL SpliceKitBRAWLookupPathScale(NSString *path,
                                          BlackmagicRawResolutionScale *outScale,
                                          uint32_t *outW, uint32_t *outH) {
    if (path.length == 0) return NO;
    std::lock_guard<std::mutex> lock(sSpliceKitBRAWDownscaleMapMutex);
    NSArray<NSNumber *> *entry = sSpliceKitBRAWDownscaleMap[path];
    if (!entry || entry.count != 3) return NO;
    if (outScale) *outScale = (BlackmagicRawResolutionScale)entry[0].intValue;
    if (outW) *outW = entry[1].unsignedIntValue;
    if (outH) *outH = entry[2].unsignedIntValue;
    return YES;
}

static BOOL SpliceKitBRAWIsAVFriendlyFourCC(uint32_t fourcc) {
    // Empirically: braw, brxq, brst make it through AVFoundation's track filter.
    // brvn and future variants get dropped — we rewrite those to brxq in a clone.
    return fourcc == 'braw' || fourcc == 'brxq' || fourcc == 'brst';
}

// Our shim template writes a 110-byte stsd entry (standard 86 bytes + 'bver' +
// 'ctrn' extension atoms). Blackmagic Cinema Camera 6K BRAWs (and some other
// variants) emit a 122-byte entry with an additional 'bfdn' extension atom,
// and AVFoundation silently drops their video track as a result. Anything
// beyond 110 bytes is treated as "needs shimming even though the fourcc is
// already AV-friendly".
static uint32_t SpliceKitBRAWReadStsdEntrySize(NSString *path, uint64_t fourccFileOffset) {
    if (fourccFileOffset < 4) return 0;
    FILE *f = fopen(path.UTF8String, "rb");
    if (!f) return 0;
    if (fseeko(f, (off_t)(fourccFileOffset - 4), SEEK_SET) != 0) { fclose(f); return 0; }
    uint8_t hdr[4] = {0};
    size_t n = fread(hdr, 1, 4, f);
    fclose(f);
    if (n != 4) return 0;
    return ((uint32_t)hdr[0] << 24) | ((uint32_t)hdr[1] << 16) |
           ((uint32_t)hdr[2] << 8)  | ((uint32_t)hdr[3]);
}

// Forward decl — defined later in this TU. Called from EnsureFourCCShim to
// read the SDK-true decode dims when building the shim stsd entry.
extern "C" BOOL SpliceKitBRAW_ReadClipMetadata(
    CFStringRef pathRef,
    uint32_t *outWidth,
    uint32_t *outHeight,
    float *outFrameRate,
    uint64_t *outFrameCount);

static NSString *SpliceKitBRAWRegisterShim(NSString *shimPath, NSString *originalPath) {
    NSMutableDictionary *map = SpliceKitBRAWShimCloneToOriginal();
    @synchronized (map) {
        map[shimPath] = originalPath;
    }
    return shimPath;
}

static NSString *SpliceKitBRAWPatchShim(NSString *originalPath, NSString *shimPath,
    SpliceKitBRAWTemporaryShim &temporary, const struct stat &info,
    uint32_t fourcc, uint64_t fourccOffset, NSUInteger pathHash) {
    @autoreleasepool {
        // Patch the stsd video entry to look like brxq's: fourcc → 'brxq',
        // entry size → 110 (truncating extension atoms so AVFoundation doesn't
        // choke on bfdn/vsrc/unknown atoms), and the fixed-layout fields at
        // offsets 16..31 (version, revision, vendor, temporalQ, spatialQ) to
        // known-good values. We preserve dimensions, hres/vres, data_size,
        // frame_count, compressor_name, depth, color_table at offsets 32..85.
        // This matches Clip.braw's entry exactly for the header, diverging
        // only in media-specific fields that AVFoundation appears not to care
        // about.
        int fd = open(temporary.path.fileSystemRepresentation, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0) return nil;
        FILE *shim = fdopen(fd, "r+b");
        if (!shim) {
            close(fd);
            return nil;
        }
        std::unique_ptr<FILE, decltype(&fclose)> handle(shim, fclose);
        // Base 110-byte Clip.braw stsd entry template (fourcc='brxq',
        // known-good header + bver/ctrn extension atoms). For stereoscopic
        // BRAWs we also append a 12-byte custom 'seye' extension atom carrying
        // the eye index (0=left, 1=right), bumping the entry to 122 bytes. The
        // VT decoder / AV hook reads that atom back via
        // CMFormatDescriptionGetExtension(… SampleDescriptionExtensionAtoms …)
        // to know which eye to request from IBlackmagicRawClipImmersiveVideo.
        static const uint8_t kClipBRXQStsdEntry[110] = {
            0x00, 0x00, 0x00, 0x6e, 0x62, 0x72, 0x78, 0x71, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
            0xd9, 0x4d, 0x55, 0x22, 0x00, 0x00, 0x00, 0x18, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00,
            0x18, 0x20, 0x0d, 0x90, 0x00, 0x48, 0x00, 0x00, 0x00, 0x48, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0x00, 0x00, 0x00, 0x0c, 0x62, 0x76, 0x65, 0x72, 0x00, 0x00,
            0x00, 0x01, 0x00, 0x00, 0x00, 0x0c, 0x63, 0x74, 0x72, 0x6e, 0x00, 0x00, 0x00, 0x01,
        };

        // Find all video trak stsd offsets. One = monoscopic; two = stereo.
        // We only enter stereo mode for exactly two video traks (left + right);
        // other multi-trak layouts aren't supported and fall back to "patch
        // first, skip rest" as before.
        std::vector<uint64_t> videoFourCCFileOffsets;
        SpliceKitBRAWFindAllVideoFourCCFileOffsets(originalPath, videoFourCCFileOffsets);
        BOOL stereoMode = (videoFourCCFileOffsets.size() == 2);

        // Container-declared dims (fallback when SDK isn't loaded yet).
        FILE *orig = fopen(originalPath.UTF8String, "rb");
        uint8_t actualW[2] = {0}, actualH[2] = {0};
        if (orig) {
            fseeko(orig, (off_t)(fourccOffset - 4 + 32), SEEK_SET);
            fread(actualW, 1, 2, orig);
            fread(actualH, 1, 2, orig);
            fclose(orig);
        }

        // SDK-reported decode dimensions — preferred so FCP's canvas matches
        // what we actually produce (e.g. anamorphic / S16 crop modes).
        uint32_t sdkWidth = 0, sdkHeight = 0;
        float sdkFrameRate = 0.0f;
        uint64_t sdkFrameCount = 0;
        BOOL haveSDKDims = SpliceKitBRAW_ReadClipMetadata(
            (__bridge CFStringRef)originalPath,
            &sdkWidth, &sdkHeight, &sdkFrameRate, &sdkFrameCount);

        // If the clip's native dims exceed Metal's max texture size, probe
        // the SDK at Half / Quarter / Eighth scales until the output fits
        // and use those dims in the shim. The decoder consults
        // sSpliceKitBRAWDownscaleMap at runtime to request the same scale.
        BlackmagicRawResolutionScale pickedScale = blackmagicRawResolutionScaleFull;
        if (haveSDKDims && (sdkWidth > kSpliceKitBRAWMaxMetalTextureDim ||
                            sdkHeight > kSpliceKitBRAWMaxMetalTextureDim)) {
            BlackmagicRawResolutionScale try_[] = {
                blackmagicRawResolutionScaleHalf,
                blackmagicRawResolutionScaleQuarter,
                blackmagicRawResolutionScaleEighth,
            };
            for (size_t i = 0; i < sizeof(try_) / sizeof(BlackmagicRawResolutionScale); ++i) {
                uint32_t probedW = 0, probedH = 0;
                if (SpliceKitBRAWProbeScaledDimsForPath(originalPath, try_[i], &probedW, &probedH) &&
                    probedW > 0 && probedH > 0 &&
                    probedW <= kSpliceKitBRAWMaxMetalTextureDim &&
                    probedH <= kSpliceKitBRAWMaxMetalTextureDim) {
                    sdkWidth = probedW;
                    sdkHeight = probedH;
                    pickedScale = try_[i];
                    break;
                }
            }
            SpliceKitBRAWRecordPathScale(originalPath, pickedScale, sdkWidth, sdkHeight);
            SpliceKitBRAWTrace([NSString stringWithFormat:
                @"[fourcc-shim] downscaled shim dims to %ux%u (scale=%d) for %@",
                sdkWidth, sdkHeight, (int)pickedScale, originalPath]);
        } else if (haveSDKDims) {
            SpliceKitBRAWRecordPathScale(originalPath, blackmagicRawResolutionScaleFull, sdkWidth, sdkHeight);
        }

        uint8_t identTag[8] = {
            (uint8_t)(pathHash >> 56), (uint8_t)(pathHash >> 48),
            (uint8_t)(pathHash >> 40), (uint8_t)(pathHash >> 32),
            (uint8_t)(pathHash >> 24), (uint8_t)(pathHash >> 16),
            (uint8_t)(pathHash >> 8),  (uint8_t)pathHash,
        };
        uint8_t skipFCC[4] = { 's', 'k', 'i', 'p' };

        // Rewrite each video trak's stsd entry. In stereo mode we append a
        // 12-byte 'seye' atom; in mono mode we keep the 110-byte layout.
        if (videoFourCCFileOffsets.empty()) {
            // Shouldn't happen — the outer path only gets here after a video
            // fourcc was found. Fall back to single-entry patch at fourccOffset.
            videoFourCCFileOffsets.push_back(fourccOffset);
        }
        for (size_t eyeIdx = 0; eyeIdx < videoFourCCFileOffsets.size(); ++eyeIdx) {
            uint64_t thisFourccOff = videoFourCCFileOffsets[eyeIdx];
            uint64_t entryStart = thisFourccOff - 4;
            if (!SpliceKitBRAWWriteShimBytes(shim, entryStart, kClipBRXQStsdEntry, sizeof(kClipBRXQStsdEntry))) return nil;
            // In stereo mode: bump entry size 110→122 and append seye atom.
            if (stereoMode) {
                uint8_t sizeBE[4] = { 0x00, 0x00, 0x00, 0x7a }; // 122
                if (!SpliceKitBRAWWriteShimBytes(shim, entryStart, sizeBE, sizeof(sizeBE))) return nil;
                uint8_t seye[12] = {
                    0x00, 0x00, 0x00, 0x0c,  // atom size = 12
                    's',  'e',  'y',  'e',   // fourcc
                    (uint8_t)eyeIdx,         // eye index (0=left, 1=right)
                    0x00, 0x00, 0x00,        // padding
                };
                if (!SpliceKitBRAWWriteShimBytes(shim, entryStart + 110, seye, sizeof(seye))) return nil;
            }
            // Dims — SDK preferred, else container fallback.
            if (haveSDKDims && sdkWidth > 0 && sdkWidth <= 0xFFFF &&
                sdkHeight > 0 && sdkHeight <= 0xFFFF) {
                uint8_t dimensions[4] = {
                    (uint8_t)(sdkWidth >> 8), (uint8_t)sdkWidth, (uint8_t)(sdkHeight >> 8), (uint8_t)sdkHeight,
                };
                if (!SpliceKitBRAWWriteShimBytes(shim, entryStart + 32, dimensions, sizeof(dimensions))) return nil;
            } else if (actualW[0] || actualW[1] || actualH[0] || actualH[1]) {
                uint8_t dimensions[4] = { actualW[0], actualW[1], actualH[0], actualH[1] };
                if (!SpliceKitBRAWWriteShimBytes(shim, entryStart + 32, dimensions, sizeof(dimensions))) return nil;
            }
            // Per-entry identity: path hash + eye index in last byte. Ensures
            // each eye's FD has distinct bytes even if AVFoundation coalesces
            // on header content only.
            identTag[7] = (uint8_t)eyeIdx;
            if (!SpliceKitBRAWWriteShimBytes(shim, entryStart + 50, identTag, sizeof(identTag))) return nil;
        }

        // Update tkhd display dims once (for the first video trak) when we
        // have SDK dims — anamorphic / cropped sensor modes need this or FCP
        // stretches the decoded pixels to the container's declared aspect.
        if (haveSDKDims && sdkWidth > 0 && sdkHeight > 0) {
            uint64_t tkhdOff = SpliceKitBRAWFindFirstVideoTkhdDisplaySizeFileOffset(originalPath);
            if (tkhdOff != 0) {
                uint32_t wFixed = sdkWidth  * 65536u;
                uint32_t hFixed = sdkHeight * 65536u;
                uint8_t wF[4] = {
                    (uint8_t)(wFixed >> 24), (uint8_t)(wFixed >> 16),
                    (uint8_t)(wFixed >> 8),  (uint8_t)(wFixed & 0xff),
                };
                uint8_t hF[4] = {
                    (uint8_t)(hFixed >> 24), (uint8_t)(hFixed >> 16),
                    (uint8_t)(hFixed >> 8),  (uint8_t)(hFixed & 0xff),
                };
                if (!SpliceKitBRAWWriteShimBytes(shim, tkhdOff, wF, sizeof(wF)) ||
                    !SpliceKitBRAWWriteShimBytes(shim, tkhdOff + sizeof(wF), hF, sizeof(hF))) return nil;
            }
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] using SDK dims %ux%u for %@",
                                sdkWidth, sdkHeight, originalPath]);
        }

        // Hide metadata (mebx) traks — rewrite their trak fourcc to 'skip'
        // so AVFoundation doesn't count them against the video-track filter.
        std::vector<uint64_t> metaOffsets;
        SpliceKitBRAWFindMetaTrakFileOffsets(originalPath, metaOffsets);
        for (uint64_t metaOff : metaOffsets) {
            if (!SpliceKitBRAWWriteShimBytes(shim, metaOff, skipFCC, sizeof(skipFCC))) return nil;
        }
        if (!metaOffsets.empty()) {
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] stripped %lu meta trak(s) for %@",
                                (unsigned long)metaOffsets.size(), originalPath]);
        }

        // Stereo handling: in mono mode we strip extra video traks and
        // vexu/hfov/tref atoms so FCP treats the clip as single-eye. In
        // stereo mode we leave those intact — FCP uses them to expose
        // left/right eyes, and our per-eye decode path handles each.
        if (!stereoMode) {
            std::vector<uint64_t> extraVideoOffsets;
            SpliceKitBRAWFindExtraVideoTrakFileOffsets(originalPath, extraVideoOffsets);
            for (uint64_t off : extraVideoOffsets) {
                if (!SpliceKitBRAWWriteShimBytes(shim, off, skipFCC, sizeof(skipFCC))) return nil;
            }
            std::vector<uint64_t> stereoAtomOffsets;
            SpliceKitBRAWFindStereoAtomFileOffsets(originalPath, stereoAtomOffsets);
            for (uint64_t off : stereoAtomOffsets) {
                if (!SpliceKitBRAWWriteShimBytes(shim, off, skipFCC, sizeof(skipFCC))) return nil;
            }
            if (!extraVideoOffsets.empty() || !stereoAtomOffsets.empty()) {
                SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] de-stereoed: stripped %lu extra video trak(s) + %lu stereo atom(s) for %@",
                                    (unsigned long)extraVideoOffsets.size(),
                                    (unsigned long)stereoAtomOffsets.size(),
                                    originalPath]);
            }
        } else {
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] stereo mode: 2 video traks patched (seye atoms 0/1) for %@",
                                originalPath]);
        }
        if (fclose(handle.release()) != 0) return nil;
        struct stat current;
        if (stat(originalPath.fileSystemRepresentation, &current) != 0 ||
            current.st_dev != info.st_dev || current.st_ino != info.st_ino || current.st_size != info.st_size ||
            current.st_mtimespec.tv_sec != info.st_mtimespec.tv_sec ||
            current.st_mtimespec.tv_nsec != info.st_mtimespec.tv_nsec) return nil;
        if (renamex_np(temporary.path.fileSystemRepresentation, shimPath.fileSystemRepresentation, RENAME_EXCL) == 0) {
            temporary.path = nil;
        } else if (errno != EEXIST) {
            return nil;
        }
        char oldFCC[5] = { (char)((fourcc>>24)&0xff), (char)((fourcc>>16)&0xff), (char)((fourcc>>8)&0xff), (char)(fourcc&0xff), 0 };
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] created %@ (patched '%s'→'brxq', %s, header @%llu) for %@",
                            shimPath, oldFCC, stereoMode ? "stereo entry=122" : "entry=110", fourccOffset, originalPath]);
    }

    return SpliceKitBRAWRegisterShim(shimPath, originalPath);
}

static NSString *SpliceKitBRAWCopyShim(NSString *originalPath, NSString *shimPath,
    struct stat info, uint32_t fourcc, uint64_t fourccOffset, NSUInteger pathHash) {
    static NSMutableSet<NSString *> *inFlight;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inFlight = [NSMutableSet set]; });
    @synchronized (inFlight) {
        if ([inFlight containsObject:originalPath]) return nil;
        [inFlight addObject:originalPath];
    }

    __block NSString *readyPath = nil;
    dispatch_block_t copyAndPatch = ^{
        @try {
            NSFileManager *files = [NSFileManager defaultManager];
            if ([files fileExistsAtPath:shimPath]) {
                readyPath = SpliceKitBRAWRegisterShim(shimPath, originalPath);
                return;
            }

            NSString *directory = shimPath.stringByDeletingLastPathComponent;
            NSError *error = nil;
            if (![files createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:&error]) {
                SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] cannot create %@: %@", directory, error.localizedDescription]);
                return;
            }
            NSNumber *bytesFree = [files attributesOfFileSystemForPath:directory error:nil][NSFileSystemFreeSize];
            if (!bytesFree || bytesFree.unsignedLongLongValue < (uint64_t)info.st_size) {
                SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] not enough cache space to copy %@", originalPath]);
                return;
            }

            SpliceKitBRAWTemporaryShim temporary;
            temporary.path = [directory stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
            // Copy file data, following a source symlink without creating one in the cache.
            int source = open(originalPath.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
            if (source < 0) return;
            int destination = open(temporary.path.fileSystemRepresentation,
                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR);
            BOOL copied = destination >= 0 && fcopyfile(source, destination, nullptr, COPYFILE_DATA) == 0;
            int copyError = errno;
            if (destination >= 0 && close(destination) != 0 && copied) {
                copied = NO;
                copyError = errno;
            }
            close(source);
            if (!copied) {
                SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] cannot copy %@: %s", originalPath, strerror(copyError)]);
                return;
            }
            readyPath = SpliceKitBRAWPatchShim(originalPath, shimPath, temporary, info, fourcc, fourccOffset, pathHash);
        } @catch (NSException *e) {
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] copy failed for %@: %@", originalPath, e.reason]);
        } @finally {
            @synchronized (inFlight) { [inFlight removeObject:originalPath]; }
        }
    };

    if ([NSThread isMainThread]) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), copyAndPatch);
        return nil;
    }
    copyAndPatch();
    return readyPath;
}

NSString *SpliceKitBRAWEnsureFourCCShim(NSString *originalPath) {
    if (originalPath.length == 0) return nil;
    struct stat info;
    if (stat(originalPath.fileSystemRepresentation, &info) != 0 || !S_ISREG(info.st_mode)) return nil;

    uint32_t fourcc = 0;
    uint64_t fourccOffset = SpliceKitBRAWFindFileFourCCOffset(originalPath, &fourcc);
    if (fourccOffset == 0 || fourcc == 0) return nil;
    uint32_t entrySize = SpliceKitBRAWReadStsdEntrySize(originalPath, fourccOffset);
    // AVFoundation may drop friendly fourccs too, when the stsd includes extra atoms.
    if (SpliceKitBRAWIsAVFriendlyFourCC(fourcc) && entrySize > 0 && entrySize <= 110) return nil;

    NSUInteger pathHash = originalPath.hash;
    NSString *filename = [NSString stringWithFormat:@"%lx-%llu-%llu-%lld-%ld-%lld-v6.braw",
        (unsigned long)pathHash, (unsigned long long)info.st_dev, (unsigned long long)info.st_ino,
        (long long)info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec, (long long)info.st_size];
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *homeDirectory = SpliceKitBRAWShimDirectory();
    NSString *homeShim = [homeDirectory stringByAppendingPathComponent:filename];
    if ([files fileExistsAtPath:homeShim]) return SpliceKitBRAWRegisterShim(homeShim, originalPath);

    NSString *cloneDirectory = homeDirectory;
    struct stat directoryInfo;
    if (stat(homeDirectory.fileSystemRepresentation, &directoryInfo) != 0 || directoryInfo.st_dev != info.st_dev) {
        cloneDirectory = [originalPath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@".SpliceKitBRAWShims"];
        if (![files createDirectoryAtPath:cloneDirectory withIntermediateDirectories:YES attributes:nil error:nil]) {
            cloneDirectory = nil;
        }
    }
    if (cloneDirectory) {
        NSString *cloneShim = [cloneDirectory stringByAppendingPathComponent:filename];
        if ([files fileExistsAtPath:cloneShim]) return SpliceKitBRAWRegisterShim(cloneShim, originalPath);
        SpliceKitBRAWTemporaryShim temporary;
        temporary.path = [cloneDirectory stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        if (clonefile(originalPath.fileSystemRepresentation, temporary.path.fileSystemRepresentation, 0) == 0 &&
            fchmodat(AT_FDCWD, temporary.path.fileSystemRepresentation, S_IRUSR | S_IWUSR, AT_SYMLINK_NOFOLLOW) == 0) {
            return SpliceKitBRAWPatchShim(originalPath, cloneShim, temporary, info, fourcc, fourccOffset, pathHash);
        }
    }
    return SpliceKitBRAWCopyShim(originalPath, homeShim, info, fourcc, fourccOffset, pathHash);
}

// Given a (possibly shim) path, return the original BRAW path the caller cares
// about — either the path itself (if not shimmed) or the pre-shim original.
NSString *SpliceKitBRAWResolveOriginalPath(NSString *path) {
    if (path.length == 0) return path;
    NSMutableDictionary *map = SpliceKitBRAWShimCloneToOriginal();
    NSString *original = nil;
    @synchronized (map) {
        original = map[path];
    }
    return original ?: path;
}

SPLICEKIT_BRAW_EXTERN_C NSString *SpliceKitBRAWResolveOriginalPathForPublic(NSString *path) {
    NSString *resolved = SpliceKitBRAWResolveOriginalPath(path);
    if (resolved.length == 0) return resolved;
    NSURL *url = [[NSURL fileURLWithPath:resolved] URLByResolvingSymlinksInPath];
    return (url.path.length > 0 ? url.path : resolved).stringByStandardizingPath;
}

#endif

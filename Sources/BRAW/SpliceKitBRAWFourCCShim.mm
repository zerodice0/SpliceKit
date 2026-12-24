//
//  SpliceKitBRAWFourCCShim.mm
//  Reads QuickTime atoms and creates shim clones for BRAW clips that AVFoundation cannot read directly.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

// MARK: - fourcc shim (patch unsupported BRAW fourccs so AVFoundation exposes the video track)

// AVFoundation's MOV parser only exposes a video track if it recognizes the
// sample-description fourcc as a known video codec. braw/brxq/brst slip through;
// brvn and other newer variants get silently dropped. To work around this we
// APFS-clone the .braw file, patch just the 4-byte fourcc in the video stsd
// from the unknown code to 'brxq', and hand AVAsset the clone. Decode still
// runs against the original file via our host SDK path (the clone→original map
// ensures the VT decoder resolves to the real path).
static NSMutableDictionary<NSString *, NSString *> *SpliceKitBRAWShimCloneToOriginal() {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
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

// Read a 32-bit BE value at (buf+off) with bounds check.
static inline uint32_t SpliceKitBRAWReadU32BE(const uint8_t *buf, size_t len, size_t off) {
    if (off + 4 > len) return 0;
    return ((uint32_t)buf[off] << 24) | ((uint32_t)buf[off+1] << 16)
         | ((uint32_t)buf[off+2] << 8)  | (uint32_t)buf[off+3];
}

// Walk moov and collect offsets (within the full buffer) of every trak atom
// whose mdia/hdlr handler_type is 'meta'. Returns the list via out vec.
// Used to strip metadata tracks by rewriting them to 'skip' (AVFoundation
// ignores any atom whose fourcc it doesn't recognize).
static void SpliceKitBRAWFindMetaTrakOffsets(const uint8_t *moovBuf, size_t moovLen, std::vector<size_t> &outOffsets) {
    if (moovLen < 16) return;
    size_t p = 8;
    while (p + 8 <= moovLen) {
        uint32_t atomSize = SpliceKitBRAWReadU32BE(moovBuf, moovLen, p);
        if (atomSize < 8 || p + atomSize > moovLen) return;
        if (moovBuf[p+4] == 't' && moovBuf[p+5] == 'r' && moovBuf[p+6] == 'a' && moovBuf[p+7] == 'k') {
            size_t trakEnd = p + atomSize;
            size_t tp = p + 8;
            while (tp + 8 <= trakEnd) {
                uint32_t tsz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, tp);
                if (tsz < 8 || tp + tsz > trakEnd) break;
                if (moovBuf[tp+4] == 'm' && moovBuf[tp+5] == 'd' && moovBuf[tp+6] == 'i' && moovBuf[tp+7] == 'a') {
                    size_t mp = tp + 8;
                    size_t mdiaEnd = tp + tsz;
                    while (mp + 8 <= mdiaEnd) {
                        uint32_t msz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, mp);
                        if (msz < 8 || mp + msz > mdiaEnd) break;
                        if (moovBuf[mp+4] == 'h' && moovBuf[mp+5] == 'd' && moovBuf[mp+6] == 'l' && moovBuf[mp+7] == 'r') {
                            if (mp + 20 <= mdiaEnd &&
                                moovBuf[mp+16] == 'm' && moovBuf[mp+17] == 'e' &&
                                moovBuf[mp+18] == 't' && moovBuf[mp+19] == 'a') {
                                outOffsets.push_back(p); // offset of trak fourcc header
                            }
                        }
                        mp += msz;
                    }
                }
                tp += tsz;
            }
        }
        p += atomSize;
    }
}

// Walk moov payload to find the offset (within the full buffer) of the 4-byte
// fourcc field inside the FIRST video trak's stsd entry. Returns 0 on failure.
static size_t SpliceKitBRAWFindVideoFourCCOffset(const uint8_t *moovBuf, size_t moovLen, uint32_t *outFourCC) {
    // moov header: 8 bytes (size + 'moov')
    if (moovLen < 16) return 0;
    // iterate moov children
    size_t p = 8; // skip moov size+type
    while (p + 8 <= moovLen) {
        uint32_t atomSize = SpliceKitBRAWReadU32BE(moovBuf, moovLen, p);
        if (atomSize < 8 || p + atomSize > moovLen) return 0;
        if (moovBuf[p+4] == 't' && moovBuf[p+5] == 'r' && moovBuf[p+6] == 'a' && moovBuf[p+7] == 'k') {
            // Descend into trak → mdia → minf → stbl → stsd
            // First, check mdia/hdlr for handler_type == 'vide'
            size_t trakEnd = p + atomSize;
            size_t tp = p + 8;
            BOOL isVideo = NO;
            size_t stsdFourCCOffset = 0;
            while (tp + 8 <= trakEnd) {
                uint32_t tsz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, tp);
                if (tsz < 8 || tp + tsz > trakEnd) break;
                if (moovBuf[tp+4] == 'm' && moovBuf[tp+5] == 'd' && moovBuf[tp+6] == 'i' && moovBuf[tp+7] == 'a') {
                    // iterate mdia children
                    size_t mp = tp + 8;
                    size_t mdiaEnd = tp + tsz;
                    while (mp + 8 <= mdiaEnd) {
                        uint32_t msz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, mp);
                        if (msz < 8 || mp + msz > mdiaEnd) break;
                        if (moovBuf[mp+4] == 'h' && moovBuf[mp+5] == 'd' && moovBuf[mp+6] == 'l' && moovBuf[mp+7] == 'r') {
                            // handler_type at offset 8(hdr)+4(vflags)+4(pre_defined) = +16
                            if (mp + 20 <= mdiaEnd &&
                                moovBuf[mp+16] == 'v' && moovBuf[mp+17] == 'i' &&
                                moovBuf[mp+18] == 'd' && moovBuf[mp+19] == 'e') {
                                isVideo = YES;
                            }
                        } else if (moovBuf[mp+4] == 'm' && moovBuf[mp+5] == 'i' && moovBuf[mp+6] == 'n' && moovBuf[mp+7] == 'f') {
                            // iterate minf children to find stbl → stsd
                            size_t np = mp + 8;
                            size_t minfEnd = mp + msz;
                            while (np + 8 <= minfEnd) {
                                uint32_t nsz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, np);
                                if (nsz < 8 || np + nsz > minfEnd) break;
                                if (moovBuf[np+4] == 's' && moovBuf[np+5] == 't' && moovBuf[np+6] == 'b' && moovBuf[np+7] == 'l') {
                                    // iterate stbl children for stsd
                                    size_t sp = np + 8;
                                    size_t stblEnd = np + nsz;
                                    while (sp + 8 <= stblEnd) {
                                        uint32_t ssz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, sp);
                                        if (ssz < 8 || sp + ssz > stblEnd) break;
                                        if (moovBuf[sp+4] == 's' && moovBuf[sp+5] == 't' && moovBuf[sp+6] == 's' && moovBuf[sp+7] == 'd') {
                                            // stsd body: 4 version+flags, 4 entry_count, then entries.
                                            // first entry: 4 size, 4 fourcc
                                            size_t entryOff = sp + 8 + 4 + 4; // stsd_size+stsd_type + vflags + entry_count
                                            if (entryOff + 8 <= sp + ssz) {
                                                stsdFourCCOffset = entryOff + 4; // skip entry size → fourcc
                                            }
                                            break;
                                        }
                                        sp += ssz;
                                    }
                                }
                                np += nsz;
                            }
                        }
                        mp += msz;
                    }
                }
                tp += tsz;
            }
            if (isVideo && stsdFourCCOffset != 0) {
                if (outFourCC) {
                    *outFourCC = SpliceKitBRAWReadU32BE(moovBuf, moovLen, stsdFourCCOffset);
                }
                return stsdFourCCOffset;
            }
        }
        p += atomSize;
    }
    return 0;
}

// Like SpliceKitBRAWFindVideoFourCCOffset but returns offsets for EVERY video
// trak's stsd first-entry fourcc (not just the first). Used by the shim to
// patch both eye traks of a stereoscopic BRAW in one pass.
static void SpliceKitBRAWFindAllVideoFourCCOffsets(const uint8_t *moovBuf, size_t moovLen, std::vector<size_t> &outOffsets) {
    if (moovLen < 16) return;
    size_t p = 8;
    while (p + 8 <= moovLen) {
        uint32_t atomSize = SpliceKitBRAWReadU32BE(moovBuf, moovLen, p);
        if (atomSize < 8 || p + atomSize > moovLen) return;
        if (moovBuf[p+4] == 't' && moovBuf[p+5] == 'r' && moovBuf[p+6] == 'a' && moovBuf[p+7] == 'k') {
            size_t trakEnd = p + atomSize;
            size_t tp = p + 8;
            BOOL isVideo = NO;
            size_t stsdFourCCOffset = 0;
            while (tp + 8 <= trakEnd) {
                uint32_t tsz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, tp);
                if (tsz < 8 || tp + tsz > trakEnd) break;
                if (moovBuf[tp+4] == 'm' && moovBuf[tp+5] == 'd' && moovBuf[tp+6] == 'i' && moovBuf[tp+7] == 'a') {
                    size_t mp = tp + 8;
                    size_t mdiaEnd = tp + tsz;
                    while (mp + 8 <= mdiaEnd) {
                        uint32_t msz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, mp);
                        if (msz < 8 || mp + msz > mdiaEnd) break;
                        if (moovBuf[mp+4] == 'h' && moovBuf[mp+5] == 'd' && moovBuf[mp+6] == 'l' && moovBuf[mp+7] == 'r') {
                            if (mp + 20 <= mdiaEnd &&
                                moovBuf[mp+16] == 'v' && moovBuf[mp+17] == 'i' &&
                                moovBuf[mp+18] == 'd' && moovBuf[mp+19] == 'e') {
                                isVideo = YES;
                            }
                        } else if (moovBuf[mp+4] == 'm' && moovBuf[mp+5] == 'i' && moovBuf[mp+6] == 'n' && moovBuf[mp+7] == 'f') {
                            size_t np = mp + 8;
                            size_t minfEnd = mp + msz;
                            while (np + 8 <= minfEnd) {
                                uint32_t nsz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, np);
                                if (nsz < 8 || np + nsz > minfEnd) break;
                                if (moovBuf[np+4] == 's' && moovBuf[np+5] == 't' && moovBuf[np+6] == 'b' && moovBuf[np+7] == 'l') {
                                    size_t sp = np + 8;
                                    size_t stblEnd = np + nsz;
                                    while (sp + 8 <= stblEnd) {
                                        uint32_t ssz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, sp);
                                        if (ssz < 8 || sp + ssz > stblEnd) break;
                                        if (moovBuf[sp+4] == 's' && moovBuf[sp+5] == 't' && moovBuf[sp+6] == 's' && moovBuf[sp+7] == 'd') {
                                            size_t entryOff = sp + 8 + 4 + 4;
                                            if (entryOff + 8 <= sp + ssz) {
                                                stsdFourCCOffset = entryOff + 4;
                                            }
                                            break;
                                        }
                                        sp += ssz;
                                    }
                                }
                                np += nsz;
                            }
                        }
                        mp += msz;
                    }
                }
                tp += tsz;
            }
            if (isVideo && stsdFourCCOffset != 0) {
                outOffsets.push_back(stsdFourCCOffset);
            }
        }
        p += atomSize;
    }
}

// Forward decl — defined just below. The file-offset wrappers above and
// below use it before it's defined in source order.
static uint64_t SpliceKitBRAWReadMoovBuffer(NSString *path, uint8_t **outBuf, size_t *outBufLen);

// File-offset wrapper returning absolute positions of each video trak's stsd
// fourcc byte. Caller rewrites those to 'brxq' (and adjusts the surrounding
// entry). Parallels SpliceKitBRAWFindFileFourCCOffset but for all video traks.
static void SpliceKitBRAWFindAllVideoFourCCFileOffsets(NSString *path, std::vector<uint64_t> &outOffsets) {
    uint8_t *buf = nullptr;
    size_t bufLen = 0;
    uint64_t moovFileOffset = SpliceKitBRAWReadMoovBuffer(path, &buf, &bufLen);
    if (!buf) return;
    std::vector<size_t> rel;
    SpliceKitBRAWFindAllVideoFourCCOffsets(buf, bufLen, rel);
    for (size_t r : rel) outOffsets.push_back(moovFileOffset + (uint64_t)r);
    free(buf);
}

// Read the full moov buffer from the .braw file; caller frees the buffer via
// free(). On success sets *outBufLen and returns the absolute file offset of
// the moov atom. Returns 0 on failure.
static uint64_t SpliceKitBRAWReadMoovBuffer(NSString *path, uint8_t **outBuf, size_t *outBufLen) {
    if (outBuf) *outBuf = nullptr;
    if (outBufLen) *outBufLen = 0;

    FILE *f = fopen(path.UTF8String, "rb");
    if (!f) return 0;
    uint64_t offset = 0;
    uint64_t moovFileOffset = 0;
    uint64_t moovSize = 0;
    while (1) {
        uint8_t hdr[16];
        if (fread(hdr, 1, 8, f) != 8) break;
        uint64_t atomSize = ((uint64_t)hdr[0] << 24) | ((uint64_t)hdr[1] << 16) | ((uint64_t)hdr[2] << 8) | hdr[3];
        uint32_t fourcc = ((uint32_t)hdr[4] << 24) | ((uint32_t)hdr[5] << 16) | ((uint32_t)hdr[6] << 8) | hdr[7];
        size_t hdrLen = 8;
        if (atomSize == 1) {
            if (fread(hdr + 8, 1, 8, f) != 8) break;
            atomSize = ((uint64_t)hdr[8] << 56) | ((uint64_t)hdr[9] << 48) | ((uint64_t)hdr[10] << 40) | ((uint64_t)hdr[11] << 32)
                     | ((uint64_t)hdr[12] << 24) | ((uint64_t)hdr[13] << 16) | ((uint64_t)hdr[14] << 8) | hdr[15];
            hdrLen = 16;
        }
        if (atomSize < hdrLen) break;
        if (fourcc == 'moov') {
            moovFileOffset = offset;
            moovSize = atomSize;
            break;
        }
        if (fseeko(f, (off_t)(offset + atomSize), SEEK_SET) != 0) break;
        offset += atomSize;
    }
    if (moovSize == 0 || moovSize > 32 * 1024 * 1024) { fclose(f); return 0; }

    uint8_t *buf = (uint8_t *)malloc((size_t)moovSize);
    if (!buf) { fclose(f); return 0; }
    if (fseeko(f, (off_t)moovFileOffset, SEEK_SET) != 0 || fread(buf, 1, (size_t)moovSize, f) != moovSize) {
        free(buf); fclose(f); return 0;
    }
    fclose(f);

    *outBuf = buf;
    *outBufLen = (size_t)moovSize;
    return moovFileOffset;
}

// Open the .braw file, locate the moov atom, read it, find the fourcc offset.
// Returns the absolute file offset of the video fourcc on success, else 0.
// Populates outFourCC with the existing fourcc.
static uint64_t SpliceKitBRAWFindFileFourCCOffset(NSString *path, uint32_t *outFourCC) {
    if (outFourCC) *outFourCC = 0;
    uint8_t *buf = nullptr;
    size_t bufLen = 0;
    uint64_t moovFileOffset = SpliceKitBRAWReadMoovBuffer(path, &buf, &bufLen);
    if (!buf) return 0;
    size_t relOff = SpliceKitBRAWFindVideoFourCCOffset(buf, bufLen, outFourCC);
    free(buf);
    if (relOff == 0) return 0;
    return moovFileOffset + (uint64_t)relOff;
}

// Returns absolute file offsets of trak-atom FOURCC bytes for every 'meta'
// handler track in the file's moov. Caller can rewrite these to 'skip' to
// make AVFoundation ignore the track entirely.
// outOffsets is populated with offsets pointing at the 4-byte 'trak' fourcc
// field (i.e. the byte AFTER the size field).
static void SpliceKitBRAWFindMetaTrakFileOffsets(NSString *path, std::vector<uint64_t> &outOffsets) {
    uint8_t *buf = nullptr;
    size_t bufLen = 0;
    uint64_t moovFileOffset = SpliceKitBRAWReadMoovBuffer(path, &buf, &bufLen);
    if (!buf) return;
    std::vector<size_t> rel;
    SpliceKitBRAWFindMetaTrakOffsets(buf, bufLen, rel);
    for (size_t r : rel) {
        // r is offset of the atom header (size field); fourcc lives at +4
        outOffsets.push_back(moovFileOffset + (uint64_t)r + 4);
    }
    free(buf);
}

// Walk moov and collect offsets (within the full buffer) of every 'trak' atom
// whose mdia/hdlr handler_type is 'vide', SKIPPING the first one. DJI and URSA
// stereoscopic BRAW files carry two video traks (left + right eye). AVFoundation
// plus FCP then synthesize a side-by-side stereo canvas twice the per-eye width,
// but only one eye ever gets decoded through our VT path — the other half of
// the render target stays at its initialized (green) color. Stripping the extra
// video traks makes FCP treat the clip as monoscopic. Returns offsets pointing
// at the atom header (size field).
static void SpliceKitBRAWFindExtraVideoTrakOffsets(const uint8_t *moovBuf, size_t moovLen, std::vector<size_t> &outOffsets) {
    if (moovLen < 16) return;
    size_t p = 8;
    bool sawVideo = false;
    while (p + 8 <= moovLen) {
        uint32_t atomSize = SpliceKitBRAWReadU32BE(moovBuf, moovLen, p);
        if (atomSize < 8 || p + atomSize > moovLen) return;
        if (moovBuf[p+4] == 't' && moovBuf[p+5] == 'r' && moovBuf[p+6] == 'a' && moovBuf[p+7] == 'k') {
            size_t trakEnd = p + atomSize;
            size_t tp = p + 8;
            bool isVideo = false;
            while (tp + 8 <= trakEnd) {
                uint32_t tsz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, tp);
                if (tsz < 8 || tp + tsz > trakEnd) break;
                if (moovBuf[tp+4] == 'm' && moovBuf[tp+5] == 'd' && moovBuf[tp+6] == 'i' && moovBuf[tp+7] == 'a') {
                    size_t mp = tp + 8;
                    size_t mdiaEnd = tp + tsz;
                    while (mp + 8 <= mdiaEnd) {
                        uint32_t msz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, mp);
                        if (msz < 8 || mp + msz > mdiaEnd) break;
                        if (moovBuf[mp+4] == 'h' && moovBuf[mp+5] == 'd' && moovBuf[mp+6] == 'l' && moovBuf[mp+7] == 'r') {
                            if (mp + 20 <= mdiaEnd &&
                                moovBuf[mp+16] == 'v' && moovBuf[mp+17] == 'i' &&
                                moovBuf[mp+18] == 'd' && moovBuf[mp+19] == 'e') {
                                isVideo = true;
                            }
                        }
                        mp += msz;
                    }
                }
                tp += tsz;
            }
            if (isVideo) {
                if (sawVideo) {
                    outOffsets.push_back(p);
                } else {
                    sawVideo = true;
                }
            }
        }
        p += atomSize;
    }
}

// Walk moov and collect offsets of stereoscopic-signaling atoms that live as
// direct children of a 'trak' atom. In the file we've seen these are 'vexu'
// (Apple video-extension — the multiview/stereoscopic 3D marker) and 'hfov'
// (horizontal field-of-view metadata paired with vexu). Stripping these so
// FCP stops treating the remaining video trak as one eye of a stereo pair.
// Also strips 'tref' — track references that might dangle after extra video
// traks are skipped. Returns offsets pointing at the atom header (size field).
static void SpliceKitBRAWFindStereoAtomOffsets(const uint8_t *moovBuf, size_t moovLen, std::vector<size_t> &outOffsets) {
    if (moovLen < 16) return;
    size_t p = 8;
    while (p + 8 <= moovLen) {
        uint32_t atomSize = SpliceKitBRAWReadU32BE(moovBuf, moovLen, p);
        if (atomSize < 8 || p + atomSize > moovLen) return;
        if (moovBuf[p+4] == 't' && moovBuf[p+5] == 'r' && moovBuf[p+6] == 'a' && moovBuf[p+7] == 'k') {
            size_t trakEnd = p + atomSize;
            size_t tp = p + 8;
            while (tp + 8 <= trakEnd) {
                uint32_t tsz = SpliceKitBRAWReadU32BE(moovBuf, moovLen, tp);
                if (tsz < 8 || tp + tsz > trakEnd) break;
                const uint8_t *fcc = moovBuf + tp + 4;
                if ((fcc[0]=='v' && fcc[1]=='e' && fcc[2]=='x' && fcc[3]=='u') ||
                    (fcc[0]=='h' && fcc[1]=='f' && fcc[2]=='o' && fcc[3]=='v') ||
                    (fcc[0]=='t' && fcc[1]=='r' && fcc[2]=='e' && fcc[3]=='f')) {
                    outOffsets.push_back(tp);
                }
                tp += tsz;
            }
        }
        p += atomSize;
    }
}

// Return the absolute file offset of the first video trak's tkhd
// display_width field (Fixed16.16, followed by display_height). 0 on failure.
// Use this to keep tkhd aligned with the stsd dims we rewrite — FCP and
// AVFoundation sometimes reconcile per-clip canvas size from tkhd, so if
// stsd says 5120×2136 but tkhd still says 5120×4272 the viewer can still
// end up stretched.
static uint64_t SpliceKitBRAWFindFirstVideoTkhdDisplaySizeFileOffset(NSString *path) {
    uint8_t *buf = nullptr;
    size_t bufLen = 0;
    uint64_t moovFileOffset = SpliceKitBRAWReadMoovBuffer(path, &buf, &bufLen);
    if (!buf) return 0;
    if (bufLen < 16) { free(buf); return 0; }
    size_t p = 8;
    uint64_t out = 0;
    while (p + 8 <= bufLen) {
        uint32_t atomSize = SpliceKitBRAWReadU32BE(buf, bufLen, p);
        if (atomSize < 8 || p + atomSize > bufLen) break;
        if (buf[p+4] == 't' && buf[p+5] == 'r' && buf[p+6] == 'a' && buf[p+7] == 'k') {
            size_t trakEnd = p + atomSize;
            size_t tp = p + 8;
            size_t tkhdBodyOff = 0;
            uint32_t tkhdBodyLen = 0;
            BOOL isVideo = NO;
            while (tp + 8 <= trakEnd) {
                uint32_t tsz = SpliceKitBRAWReadU32BE(buf, bufLen, tp);
                if (tsz < 8 || tp + tsz > trakEnd) break;
                if (buf[tp+4] == 't' && buf[tp+5] == 'k' && buf[tp+6] == 'h' && buf[tp+7] == 'd') {
                    tkhdBodyOff = tp + 8;
                    tkhdBodyLen = tsz - 8;
                } else if (buf[tp+4] == 'm' && buf[tp+5] == 'd' && buf[tp+6] == 'i' && buf[tp+7] == 'a') {
                    size_t mp = tp + 8;
                    size_t mdiaEnd = tp + tsz;
                    while (mp + 8 <= mdiaEnd) {
                        uint32_t msz = SpliceKitBRAWReadU32BE(buf, bufLen, mp);
                        if (msz < 8 || mp + msz > mdiaEnd) break;
                        if (buf[mp+4] == 'h' && buf[mp+5] == 'd' && buf[mp+6] == 'l' && buf[mp+7] == 'r' &&
                            mp + 20 <= mdiaEnd &&
                            buf[mp+16] == 'v' && buf[mp+17] == 'i' &&
                            buf[mp+18] == 'd' && buf[mp+19] == 'e') {
                            isVideo = YES;
                        }
                        mp += msz;
                    }
                }
                tp += tsz;
            }
            if (isVideo && tkhdBodyOff && tkhdBodyLen >= 84) {
                uint8_t ver = buf[tkhdBodyOff];
                // v0: flags(4) ctime(4) mtime(4) track_id(4) reserved(4) dur(4)
                //     reserved(8) layer(2) altgrp(2) vol(2) reserved(2) matrix(36)
                //     -> w(4) h(4)
                // v1: flags(4) ctime(8) mtime(8) track_id(4) reserved(4) dur(8)
                //     reserved(8) layer(2) altgrp(2) vol(2) reserved(2) matrix(36)
                //     -> w(4) h(4)
                size_t off = 0;
                if (ver == 0 && tkhdBodyLen >= 84)       off = 4+4+4+4+4+4+8+2+2+2+2+36;
                else if (ver == 1 && tkhdBodyLen >= 96)  off = 4+8+8+4+4+8+8+2+2+2+2+36;
                if (off > 0 && off + 8 <= tkhdBodyLen) {
                    out = moovFileOffset + (uint64_t)(tkhdBodyOff + off);
                    break;
                }
            }
        }
        p += atomSize;
    }
    free(buf);
    return out;
}

// File-offset wrappers for the two stereo-signal rewriters, matching the
// +4 (fourcc field) convention used by SpliceKitBRAWFindMetaTrakFileOffsets.
static void SpliceKitBRAWFindExtraVideoTrakFileOffsets(NSString *path, std::vector<uint64_t> &outOffsets) {
    uint8_t *buf = nullptr;
    size_t bufLen = 0;
    uint64_t moovFileOffset = SpliceKitBRAWReadMoovBuffer(path, &buf, &bufLen);
    if (!buf) return;
    std::vector<size_t> rel;
    SpliceKitBRAWFindExtraVideoTrakOffsets(buf, bufLen, rel);
    for (size_t r : rel) {
        outOffsets.push_back(moovFileOffset + (uint64_t)r + 4);
    }
    free(buf);
}

static void SpliceKitBRAWFindStereoAtomFileOffsets(NSString *path, std::vector<uint64_t> &outOffsets) {
    uint8_t *buf = nullptr;
    size_t bufLen = 0;
    uint64_t moovFileOffset = SpliceKitBRAWReadMoovBuffer(path, &buf, &bufLen);
    if (!buf) return;
    std::vector<size_t> rel;
    SpliceKitBRAWFindStereoAtomOffsets(buf, bufLen, rel);
    for (size_t r : rel) {
        outOffsets.push_back(moovFileOffset + (uint64_t)r + 4);
    }
    free(buf);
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

// Ensure the shim file exists for `originalPath`. Returns the shim path, or
// nil if shimming isn't needed (fourcc already friendly) or failed.
// When a shim is created, records clone→original mapping in the shim registry.
NSString *SpliceKitBRAWEnsureFourCCShim(NSString *originalPath) {
    if (originalPath.length == 0) return nil;
    if (![[NSFileManager defaultManager] fileExistsAtPath:originalPath]) return nil;

    uint32_t fourcc = 0;
    uint64_t fourccOffset = SpliceKitBRAWFindFileFourCCOffset(originalPath, &fourcc);
    if (fourccOffset == 0 || fourcc == 0) {
        return nil; // couldn't parse — let AVAsset try the real file
    }
    BOOL friendlyFourCC = SpliceKitBRAWIsAVFriendlyFourCC(fourcc);
    uint32_t entrySize = SpliceKitBRAWReadStsdEntrySize(originalPath, fourccOffset);
    // Friendly fourcc + clean 110-byte entry = AVFoundation is happy. Anything
    // larger means Blackmagic tacked on an extension atom (e.g. 'bfdn' from
    // Cinema Camera 6K BRAWs) that AVFoundation's MOV parser rejects, so we
    // shim those too and rewrite the entry to the 110-byte template.
    if (friendlyFourCC && entrySize > 0 && entrySize <= 110) {
        return nil;
    }
    if (friendlyFourCC) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] forcing shim for friendly fourcc 0x%08x with %u-byte stsd entry (%@)",
                            fourcc, entrySize, originalPath]);
    }

    // Cache shim by (path, fourcc). Filename is deterministic from inode+mtime
    // so stale shims don't accumulate.
    NSError *err = nil;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:originalPath error:&err];
    if (!attrs) return nil;
    NSNumber *size = attrs[NSFileSize];
    NSDate *mtime = attrs[NSFileModificationDate];
    // Include a shim-schema version so bumping the patch logic (e.g. adding a
    // de-stereo pass) invalidates cached shims on existing installs instead
    // of silently continuing to serve pre-fix files.
    NSString *ident = [NSString stringWithFormat:@"%@-%.0f-%llu-v5",
                       [[originalPath lastPathComponent] stringByDeletingPathExtension],
                       mtime.timeIntervalSince1970, size.unsignedLongLongValue];
    NSString *shimPath = [[SpliceKitBRAWShimDirectory() stringByAppendingPathComponent:ident] stringByAppendingPathExtension:@"braw"];

    if (![[NSFileManager defaultManager] fileExistsAtPath:shimPath]) {
        // APFS clone (COW): near-zero cost on same volume; falls back to copy
        // otherwise. Use clonefile() directly so we can pass proper flags.
        int rc = clonefile(originalPath.UTF8String, shimPath.UTF8String, 0);
        if (rc != 0) {
            NSError *copyErr = nil;
            if (![[NSFileManager defaultManager] copyItemAtPath:originalPath toPath:shimPath error:&copyErr]) {
                SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] clonefile+copy failed for %@: %@", originalPath, copyErr.localizedDescription]);
                return nil;
            }
        }
        // Patch the stsd video entry to look like brxq's: fourcc → 'brxq',
        // entry size → 110 (truncating extension atoms so AVFoundation doesn't
        // choke on bfdn/vsrc/unknown atoms), and the fixed-layout fields at
        // offsets 16..31 (version, revision, vendor, temporalQ, spatialQ) to
        // known-good values. We preserve dimensions, hres/vres, data_size,
        // frame_count, compressor_name, depth, color_table at offsets 32..85.
        // This matches Clip.braw's entry exactly for the header, diverging
        // only in media-specific fields that AVFoundation appears not to care
        // about.
        FILE *shim = fopen(shimPath.UTF8String, "r+b");
        if (!shim) {
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] cannot reopen shim for patching: %@", shimPath]);
            return nil;
        }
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

        NSUInteger hash = originalPath.hash;
        uint8_t identTag[8] = {
            (uint8_t)(hash >> 56), (uint8_t)(hash >> 48),
            (uint8_t)(hash >> 40), (uint8_t)(hash >> 32),
            (uint8_t)(hash >> 24), (uint8_t)(hash >> 16),
            (uint8_t)(hash >> 8),  (uint8_t)(hash),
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
            if (fseeko(shim, (off_t)entryStart, SEEK_SET) != 0 ||
                fwrite(kClipBRXQStsdEntry, 1, sizeof(kClipBRXQStsdEntry), shim) != sizeof(kClipBRXQStsdEntry)) {
                fclose(shim);
                return nil;
            }
            // In stereo mode: bump entry size 110→122 and append seye atom.
            if (stereoMode) {
                uint8_t sizeBE[4] = { 0x00, 0x00, 0x00, 0x7a }; // 122
                if (fseeko(shim, (off_t)entryStart, SEEK_SET) == 0) {
                    fwrite(sizeBE, 1, 4, shim);
                }
                uint8_t seye[12] = {
                    0x00, 0x00, 0x00, 0x0c,  // atom size = 12
                    's',  'e',  'y',  'e',   // fourcc
                    (uint8_t)eyeIdx,         // eye index (0=left, 1=right)
                    0x00, 0x00, 0x00,        // padding
                };
                if (fseeko(shim, (off_t)(entryStart + 110), SEEK_SET) == 0) {
                    fwrite(seye, 1, sizeof(seye), shim);
                }
            }
            // Dims — SDK preferred, else container fallback.
            if (haveSDKDims && sdkWidth > 0 && sdkWidth <= 0xFFFF &&
                sdkHeight > 0 && sdkHeight <= 0xFFFF) {
                uint8_t wBE[2] = { (uint8_t)(sdkWidth >> 8),  (uint8_t)(sdkWidth & 0xff) };
                uint8_t hBE[2] = { (uint8_t)(sdkHeight >> 8), (uint8_t)(sdkHeight & 0xff) };
                if (fseeko(shim, (off_t)(entryStart + 32), SEEK_SET) == 0) {
                    fwrite(wBE, 1, 2, shim);
                    fwrite(hBE, 1, 2, shim);
                }
            } else if (actualW[0] || actualW[1] || actualH[0] || actualH[1]) {
                if (fseeko(shim, (off_t)(entryStart + 32), SEEK_SET) == 0) {
                    fwrite(actualW, 1, 2, shim);
                    fwrite(actualH, 1, 2, shim);
                }
            }
            // Per-entry identity: path hash + eye index in last byte. Ensures
            // each eye's FD has distinct bytes even if AVFoundation coalesces
            // on header content only.
            if (fseeko(shim, (off_t)(entryStart + 50), SEEK_SET) == 0) {
                uint8_t perEye[8];
                memcpy(perEye, identTag, 8);
                perEye[7] = (uint8_t)eyeIdx;
                fwrite(perEye, 1, sizeof(perEye), shim);
            }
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
                if (fseeko(shim, (off_t)tkhdOff, SEEK_SET) == 0) {
                    fwrite(wF, 1, 4, shim);
                    fwrite(hF, 1, 4, shim);
                }
            }
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] using SDK dims %ux%u for %@",
                                sdkWidth, sdkHeight, originalPath]);
        }

        // Hide metadata (mebx) traks — rewrite their trak fourcc to 'skip'
        // so AVFoundation doesn't count them against the video-track filter.
        std::vector<uint64_t> metaOffsets;
        SpliceKitBRAWFindMetaTrakFileOffsets(originalPath, metaOffsets);
        for (uint64_t metaOff : metaOffsets) {
            if (fseeko(shim, (off_t)metaOff, SEEK_SET) != 0) continue;
            if (fwrite(skipFCC, 1, 4, shim) != 4) continue;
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
                if (fseeko(shim, (off_t)off, SEEK_SET) != 0) continue;
                if (fwrite(skipFCC, 1, 4, shim) != 4) continue;
            }
            std::vector<uint64_t> stereoAtomOffsets;
            SpliceKitBRAWFindStereoAtomFileOffsets(originalPath, stereoAtomOffsets);
            for (uint64_t off : stereoAtomOffsets) {
                if (fseeko(shim, (off_t)off, SEEK_SET) != 0) continue;
                if (fwrite(skipFCC, 1, 4, shim) != 4) continue;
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
        fclose(shim);
        char oldFCC[5] = { (char)((fourcc>>24)&0xff), (char)((fourcc>>16)&0xff), (char)((fourcc>>8)&0xff), (char)(fourcc&0xff), 0 };
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[fourcc-shim] created %@ (patched '%s'→'brxq', %s, header @%llu) for %@",
                            shimPath, oldFCC, stereoMode ? "stereo entry=122" : "entry=110", fourccOffset, originalPath]);
    }

    NSMutableDictionary *map = SpliceKitBRAWShimCloneToOriginal();
    @synchronized (map) {
        map[shimPath] = originalPath;
    }
    return shimPath;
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

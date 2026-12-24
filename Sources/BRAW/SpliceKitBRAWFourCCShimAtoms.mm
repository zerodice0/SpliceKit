//
//  SpliceKitBRAWFourCCShimAtoms.mm
//  Reads QuickTime movie atoms and locates the fields needed to patch BRAW shims.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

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
void SpliceKitBRAWFindAllVideoFourCCFileOffsets(NSString *path, std::vector<uint64_t> &outOffsets) {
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
    struct stat info;
    if (fstat(fileno(f), &info) != 0 || info.st_size < 8) {
        fclose(f);
        return 0;
    }
    const uint64_t fileSize = (uint64_t)info.st_size;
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
        if (atomSize < hdrLen || atomSize > fileSize - offset) break;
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
uint64_t SpliceKitBRAWFindFileFourCCOffset(NSString *path, uint32_t *outFourCC) {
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
void SpliceKitBRAWFindMetaTrakFileOffsets(NSString *path, std::vector<uint64_t> &outOffsets) {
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
uint64_t SpliceKitBRAWFindFirstVideoTkhdDisplaySizeFileOffset(NSString *path) {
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
void SpliceKitBRAWFindExtraVideoTrakFileOffsets(NSString *path, std::vector<uint64_t> &outOffsets) {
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

void SpliceKitBRAWFindStereoAtomFileOffsets(NSString *path, std::vector<uint64_t> &outOffsets) {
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

#endif

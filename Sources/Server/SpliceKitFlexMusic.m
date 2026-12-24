//
//  SpliceKitFlexMusic.m
//  Looks up the FlexMusic library and its songs.
//

#import "SpliceKitFlexMusicInternal.h"

#pragma mark - FlexMusic & Montage Maker
//
// FlexMusic is FCP's dynamic soundtrack system — royalty-free songs that render
// to any duration with proper musical phrasing. Montage Maker uses FlexMusic
// timing data + clip analysis to auto-assemble highlight reels.
//

// ---------- FlexMusic static state ----------
static id sFMSongLibrary = nil; // FMSongLibrary singleton

id SpliceKit_getFlexMusicLibrary(void) {
    if (sFMSongLibrary) return sFMSongLibrary;

    Class fmLib = objc_getClass("FMSongLibrary");
    if (!fmLib) return nil;

    // Use the shared singleton factory — sharedLibraryWithOptions:
    SEL sharedSel = NSSelectorFromString(@"sharedLibraryWithOptions:");
    if ([fmLib respondsToSelector:sharedSel]) {
        sFMSongLibrary = ((id (*)(id, SEL, id))objc_msgSend)((id)fmLib, sharedSel, @{});
    }

    // Fallback: alloc/initWithOptions:
    if (!sFMSongLibrary) {
        id instance = ((id (*)(id, SEL))objc_msgSend)((id)fmLib, @selector(alloc));
        if (instance) {
            SEL initSel = NSSelectorFromString(@"initWithOptions:");
            if ([instance respondsToSelector:initSel]) {
                sFMSongLibrary = ((id (*)(id, SEL, id))objc_msgSend)(instance, initSel, @{});
            } else {
                sFMSongLibrary = ((id (*)(id, SEL))objc_msgSend)(instance, @selector(init));
            }
        }
    }

    return sFMSongLibrary;
}

// Helper: look up an NSString* constant from FlexMusicKit by symbol name
NSString *SpliceKit_flexMusicConstant(const char *symbolName) {
    void *ptr = dlsym(RTLD_DEFAULT, symbolName);
    if (!ptr) return nil;
    CFStringRef *cfPtr = (CFStringRef *)ptr;
    return (__bridge NSString *)(*cfPtr);
}

NSString *SpliceKit_flexMusicDurationError(double seconds) {
    return isfinite(seconds) && seconds > 0 && seconds <= 4 * 60 * 60
        ? nil : @"durationSeconds must be a finite number greater than 0 and at most 14400 (4 hours)";
}

id SpliceKit_resolveFlexMusicSong(NSString *handle, NSString *songUID) {
    id song = handle.length ? SpliceKit_resolveHandle(handle) : nil;
    if (!song && songUID.length) {
        id library = SpliceKit_getFlexMusicLibrary();
        SEL selector = @selector(songForUID:);
        if ([library respondsToSelector:selector]) {
            song = ((id (*)(id, SEL, id))objc_msgSend)(library, selector, songUID);
        }
    }
    return song;
}

id SpliceKit_flexMusicRendition(id song, double seconds, NSDictionary *defaultOptions) {
    SEL renditionSel = @selector(renditionForDuration:withOptions:);
    if (![song respondsToSelector:renditionSel]) return nil;

    Class flexMusic = objc_getClass("FFAnchoredFlexMusicObject");
    SEL optionsSel = @selector(optionsForDuration:);
    Method method = flexMusic ? class_getClassMethod(flexMusic, optionsSel) : NULL;
    NSMethodSignature *signature = method ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)] : nil;
    id options = signature.numberOfArguments == 3 && signature.methodReturnType[0] == '@' &&
        strcmp([signature getArgumentTypeAtIndex:2], @encode(double)) == 0
        ? ((id (*)(id, SEL, double))objc_msgSend)(flexMusic, optionsSel, seconds) : nil;
    SpliceKit_CMTime time = SpliceKit_cmtimeFromSeconds(seconds);
    if (time.value == 0) time.value = 1;
    return ((id (*)(id, SEL, SpliceKit_CMTime, id))objc_msgSend)(
        song, renditionSel, time, options ?: defaultOptions);
}

double SpliceKit_flexMusicFittedSeconds(id rendition, double requested) {
    SEL selector = @selector(duration);
    NSMethodSignature *signature = [rendition methodSignatureForSelector:selector];
    // An integer return does not establish the unit of the duration.
    if (signature.numberOfArguments != 2 ||
        strcmp(signature.methodReturnType, @encode(CMTime)) != 0) return requested;
    CMTime time = ((CMTime (*)(id, SEL))STRET_MSG)(rendition, selector);
    double seconds = CMTimeGetSeconds(time);
    return SpliceKit_flexMusicDurationError(seconds) ? requested : seconds;
}

// ---------- 1. flexmusic.listSongs ----------
NSDictionary *SpliceKit_handleFlexMusicListSongs(NSDictionary *params) {
    NSString *filter = params[@"filter"];

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id library = SpliceKit_getFlexMusicLibrary();
            if (!library) {
                result = @{@"error": @"FMSongLibrary not available (FlexMusicKit framework not loaded)"};
                return;
            }

            // Try multiple selectors to get songs
            id songs = nil;

            // 1. bundledSongs — locally available songs
            SEL bundledSel = NSSelectorFromString(@"bundledSongs");
            if ([library respondsToSelector:bundledSel]) {
                songs = ((id (*)(id, SEL))objc_msgSend)(library, bundledSel);
            }

            // 2. fetchSongsWithOptions: — returns array directly (synchronous)
            if (!songs || ([songs isKindOfClass:[NSArray class]] && [(NSArray *)songs count] == 0)) {
                SEL fetchSel = NSSelectorFromString(@"fetchSongsWithOptions:");
                if ([library respondsToSelector:fetchSel]) {
                    Class fetchOptClass = objc_getClass("FMFetchOptions");
                    id fetchOpts = nil;
                    if (fetchOptClass) {
                        fetchOpts = ((id (*)(id, SEL))objc_msgSend)(
                            ((id (*)(id, SEL))objc_msgSend)((id)fetchOptClass, @selector(alloc)),
                            @selector(init));
                    }
                    id fetched = ((id (*)(id, SEL, id))objc_msgSend)(library, fetchSel, fetchOpts);
                    if (fetched && [fetched isKindOfClass:[NSArray class]] && [(NSArray *)fetched count] > 0) {
                        songs = fetched;
                    }
                }
            }

            // 3. Try generic accessors
            if (!songs || ([songs isKindOfClass:[NSArray class]] && [(NSArray *)songs count] == 0)) {
                for (NSString *selName in @[@"songs", @"availableSongs", @"allSongs"]) {
                    SEL sel = NSSelectorFromString(selName);
                    if ([library respondsToSelector:sel]) {
                        id result2 = ((id (*)(id, SEL))objc_msgSend)(library, sel);
                        if (result2 && [result2 isKindOfClass:[NSArray class]] && [(NSArray *)result2 count] > 0) {
                            songs = result2;
                            break;
                        }
                    }
                }
            }

            // Also try FFFlexMusicLibrary from Flexo as fallback
            if (!songs) {
                Class ffFlexLib = objc_getClass("FFFlexMusicLibrary");
                if (ffFlexLib) {
                    SEL sharedSel = NSSelectorFromString(@"sharedLibrary");
                    if ([ffFlexLib respondsToSelector:sharedSel]) {
                        id ffLib = ((id (*)(id, SEL))objc_msgSend)((id)ffFlexLib, sharedSel);
                        if (ffLib) {
                            SEL fSongsSel = NSSelectorFromString(@"songs");
                            if ([ffLib respondsToSelector:fSongsSel]) {
                                songs = ((id (*)(id, SEL))objc_msgSend)(ffLib, fSongsSel);
                            }
                        }
                    }
                }
            }

            if (!songs || (![songs isKindOfClass:[NSArray class]] && ![songs isKindOfClass:[NSSet class]])) {
                result = @{@"error": @"Could not retrieve songs from FMSongLibrary",
                           @"libraryClass": NSStringFromClass([library class])};
                return;
            }

            // Normalize to array
            NSArray *songArray = [songs isKindOfClass:[NSSet class]] ? [(NSSet *)songs allObjects] : (NSArray *)songs;

            NSMutableArray *songList = [NSMutableArray array];
            for (id song in songArray) {
                @autoreleasepool {
                    NSMutableDictionary *info = [NSMutableDictionary dictionary];

                    // UID / identifier
                    SEL uidSel = NSSelectorFromString(@"songUID");
                    SEL idSel = NSSelectorFromString(@"identifier");
                    NSString *uid = nil;
                    if ([song respondsToSelector:uidSel]) {
                        uid = ((id (*)(id, SEL))objc_msgSend)(song, uidSel);
                    } else if ([song respondsToSelector:idSel]) {
                        uid = ((id (*)(id, SEL))objc_msgSend)(song, idSel);
                    }
                    if (uid) info[@"uid"] = uid;

                    // Name
                    SEL nameSel = NSSelectorFromString(@"name");
                    SEL dispSel = @selector(displayName);
                    NSString *name = nil;
                    if ([song respondsToSelector:nameSel]) {
                        name = ((id (*)(id, SEL))objc_msgSend)(song, nameSel);
                    } else if ([song respondsToSelector:dispSel]) {
                        name = ((id (*)(id, SEL))objc_msgSend)(song, dispSel);
                    }
                    if (name) info[@"name"] = name;

                    // Metadata
                    SEL metaSel = NSSelectorFromString(@"metadata");
                    if ([song respondsToSelector:metaSel]) {
                        id metadata = ((id (*)(id, SEL))objc_msgSend)(song, metaSel);
                        if (metadata) {
                            SEL artistSel = NSSelectorFromString(@"artistName");
                            if ([metadata respondsToSelector:artistSel]) {
                                id artist = ((id (*)(id, SEL))objc_msgSend)(metadata, artistSel);
                                if (artist) info[@"artist"] = artist;
                            }
                            SEL genreSel = NSSelectorFromString(@"genres");
                            if ([metadata respondsToSelector:genreSel]) {
                                id genres = ((id (*)(id, SEL))objc_msgSend)(metadata, genreSel);
                                if (genres) info[@"genres"] = genres;
                            }
                        }
                    }

                    // Duration
                    SEL durSel = NSSelectorFromString(@"naturalDuration");
                    if ([song respondsToSelector:durSel]) {
                        SpliceKit_CMTime dur = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(song, durSel);
                        info[@"durationSeconds"] = @(SpliceKit_cmtimeToSeconds(dur));
                    }

                    // Filter
                    if (filter.length > 0) {
                        NSString *lowerFilter = [filter lowercaseString];
                        NSString *nameStr = info[@"name"] ?: @"";
                        NSString *artistStr = info[@"artist"] ?: @"";
                        BOOL matches = [[nameStr lowercaseString] containsString:lowerFilter] ||
                                       [[artistStr lowercaseString] containsString:lowerFilter];
                        if (!matches) continue;
                    }

                    // Store handle
                    NSString *handle = SpliceKit_storeHandle(song);
                    info[@"handle"] = handle;

                    [songList addObject:info];
                }
            }

            result = @{@"songs": songList, @"count": @(songList.count)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to list songs"};
}

// ---------- 2. flexmusic.getSong ----------
NSDictionary *SpliceKit_handleFlexMusicGetSong(NSDictionary *params) {
    NSString *songUID = params[@"songUID"];
    NSString *handle = params[@"handle"];
    if (!songUID && !handle) return @{@"error": @"songUID or handle parameter required"};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id song = nil;

            // Resolve by handle first
            if (handle) {
                song = SpliceKit_resolveHandle(handle);
            }

            // Resolve by UID via library
            if (!song && songUID) {
                id library = SpliceKit_getFlexMusicLibrary();
                if (library) {
                    SEL forUIDSel = NSSelectorFromString(@"songForUID:");
                    if ([library respondsToSelector:forUIDSel]) {
                        song = ((id (*)(id, SEL, id))objc_msgSend)(library, forUIDSel, songUID);
                    }
                }
                // Try FFFlexMusicLibrary fallback
                if (!song) {
                    Class ffFlexLib = objc_getClass("FFFlexMusicLibrary");
                    if (ffFlexLib) {
                        SEL sharedSel = NSSelectorFromString(@"sharedLibrary");
                        if ([ffFlexLib respondsToSelector:sharedSel]) {
                            id ffLib = ((id (*)(id, SEL))objc_msgSend)((id)ffFlexLib, sharedSel);
                            if (ffLib) {
                                SEL fForUIDSel = NSSelectorFromString(@"songForUID:");
                                if ([ffLib respondsToSelector:fForUIDSel]) {
                                    song = ((id (*)(id, SEL, id))objc_msgSend)(ffLib, fForUIDSel, songUID);
                                }
                            }
                        }
                    }
                }
            }

            if (!song) {
                result = @{@"error": @"Song not found"};
                return;
            }

            NSMutableDictionary *info = [NSMutableDictionary dictionary];
            info[@"class"] = NSStringFromClass([song class]);

            // UID
            SEL uidSel = NSSelectorFromString(@"songUID");
            SEL idSel = NSSelectorFromString(@"identifier");
            if ([song respondsToSelector:uidSel]) {
                id uid = ((id (*)(id, SEL))objc_msgSend)(song, uidSel);
                if (uid) info[@"uid"] = uid;
            } else if ([song respondsToSelector:idSel]) {
                id uid = ((id (*)(id, SEL))objc_msgSend)(song, idSel);
                if (uid) info[@"uid"] = uid;
            }

            // Name
            SEL nameSel = NSSelectorFromString(@"name");
            if ([song respondsToSelector:nameSel]) {
                id name = ((id (*)(id, SEL))objc_msgSend)(song, nameSel);
                if (name) info[@"name"] = name;
            }

            // Metadata
            SEL metaSel = NSSelectorFromString(@"metadata");
            if ([song respondsToSelector:metaSel]) {
                id metadata = ((id (*)(id, SEL))objc_msgSend)(song, metaSel);
                if (metadata) {
                    NSMutableDictionary *meta = [NSMutableDictionary dictionary];

                    SEL artistSel = NSSelectorFromString(@"artistName");
                    if ([metadata respondsToSelector:artistSel]) {
                        id v = ((id (*)(id, SEL))objc_msgSend)(metadata, artistSel);
                        if (v) meta[@"artist"] = v;
                    }
                    SEL moodSel = NSSelectorFromString(@"mood");
                    if ([metadata respondsToSelector:moodSel]) {
                        id v = ((id (*)(id, SEL))objc_msgSend)(metadata, moodSel);
                        if (v) meta[@"mood"] = v;
                    }
                    SEL paceSel = NSSelectorFromString(@"pace");
                    if ([metadata respondsToSelector:paceSel]) {
                        id v = ((id (*)(id, SEL))objc_msgSend)(metadata, paceSel);
                        if (v) meta[@"pace"] = v;
                    }
                    SEL genreSel = NSSelectorFromString(@"genres");
                    if ([metadata respondsToSelector:genreSel]) {
                        id v = ((id (*)(id, SEL))objc_msgSend)(metadata, genreSel);
                        if (v) meta[@"genres"] = v;
                    }
                    SEL arousalSel = NSSelectorFromString(@"arousal");
                    if ([metadata respondsToSelector:arousalSel]) {
                        id v = ((id (*)(id, SEL))objc_msgSend)(metadata, arousalSel);
                        if (v) meta[@"arousal"] = v;
                    }
                    SEL valenceSel = NSSelectorFromString(@"valence");
                    if ([metadata respondsToSelector:valenceSel]) {
                        id v = ((id (*)(id, SEL))objc_msgSend)(metadata, valenceSel);
                        if (v) meta[@"valence"] = v;
                    }

                    info[@"metadata"] = meta;
                }
            }

            // Durations
            SEL natDurSel = NSSelectorFromString(@"naturalDuration");
            if ([song respondsToSelector:natDurSel]) {
                SpliceKit_CMTime dur = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(song, natDurSel);
                info[@"naturalDurationSeconds"] = @(SpliceKit_cmtimeToSeconds(dur));
            }
            SEL minDurSel = NSSelectorFromString(@"minimumDuration");
            if ([song respondsToSelector:minDurSel]) {
                SpliceKit_CMTime dur = ((SpliceKit_CMTime (*)(id, SEL))STRET_MSG)(song, minDurSel);
                info[@"minimumDurationSeconds"] = @(SpliceKit_cmtimeToSeconds(dur));
            }
            SEL idealSel = NSSelectorFromString(@"idealDurations");
            if ([song respondsToSelector:idealSel]) {
                id ideals = ((id (*)(id, SEL))objc_msgSend)(song, idealSel);
                if ([ideals isKindOfClass:[NSArray class]]) {
                    info[@"idealDurations"] = ideals;
                }
            }

            // Song format
            SEL fmtSel = NSSelectorFromString(@"songFormat");
            if ([song respondsToSelector:fmtSel]) {
                id fmt = ((id (*)(id, SEL))objc_msgSend)(song, fmtSel);
                if (fmt) info[@"songFormat"] = fmt;
            }

            // Store handle
            NSString *h = SpliceKit_storeHandle(song);
            info[@"handle"] = h;

            result = info;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Failed to get song"};
}

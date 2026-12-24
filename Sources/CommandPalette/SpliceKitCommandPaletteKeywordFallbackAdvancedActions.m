//
//  SpliceKitCommandPaletteKeywordFallbackAdvancedActions.m
//  Matches lower-priority media, project, advanced editing, and named effect keywords.
//

#import "SpliceKitCommandPaletteInternal.h"

static BOOL SpliceKitKeywordFallbackMatchMediaAndProject(NSString *q, NSMutableArray *actions) {
    // ── Audio extras ──
    if ([q containsString:@"mute"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"volumeMute"}];
    } else if ([q containsString:@"fade in"] && [q containsString:@"audio"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"addAudioFadeIn"}];
    } else if ([q containsString:@"fade out"] && [q containsString:@"audio"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"addAudioFadeOut"}];
    } else if ([q containsString:@"channel eq"] || [q containsString:@"equaliz"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"addChannelEQ"}];
    } else if ([q containsString:@"enhance audio"] || [q containsString:@"audio enhance"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"enhanceAudio"}];
    } else if ([q containsString:@"match audio"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"matchAudio"}];
    } else if ([q containsString:@"expand audio"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"expandAudioComponents"}];
    }
    // ── Multicam ──
    else if ([q containsString:@"multicam"] || [q containsString:@"multi-cam"] || [q containsString:@"multi cam"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"createMulticamClip"}];
    } else if ([q containsString:@"switch"] && [q containsString:@"angle"]) {
        if ([q containsString:@"4"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"switchAngle04"}];
        } else if ([q containsString:@"3"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"switchAngle03"}];
        } else if ([q containsString:@"2"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"switchAngle02"}];
        } else {
            [actions addObject:@{@"type": @"timeline", @"action": @"switchAngle01"}];
        }
    } else if ([q containsString:@"camera"] && ([q containsString:@"switch"] || [q containsString:@"cam"])) {
        if ([q containsString:@"4"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"switchAngle04"}];
        } else if ([q containsString:@"3"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"switchAngle03"}];
        } else if ([q containsString:@"2"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"switchAngle02"}];
        } else {
            [actions addObject:@{@"type": @"timeline", @"action": @"switchAngle01"}];
        }
    }
    // ── Rating ──
    else if ([q containsString:@"favorite"] || [q containsString:@"favourite"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"favorite"}];
    } else if ([q containsString:@"reject"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"reject"}];
    } else if ([q containsString:@"unrate"] || [q containsString:@"remove rating"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"unrate"}];
    }
    // ── Captions ──
    else if ([q containsString:@"caption"] || [q containsString:@"subtitle"]) {
        if ([q containsString:@"split"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"splitCaption"}];
        } else if ([q containsString:@"overlap"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"resolveOverlaps"}];
        } else if ([q containsString:@"import"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"importCaptions"}];
        } else {
            [actions addObject:@{@"type": @"timeline", @"action": @"addCaption"}];
        }
    }
    // ── Project / Library ──
    else if ([q containsString:@"duplicate project"] || [q containsString:@"copy project"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"duplicateProject"}];
    } else if ([q containsString:@"snapshot"] || [q containsString:@"backup project"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"snapshotProject"}];
    } else if ([q containsString:@"project properties"] || [q containsString:@"project settings"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"projectProperties"}];
    } else if ([q containsString:@"library properties"] || [q containsString:@"library info"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"libraryProperties"}];
    } else if ([q containsString:@"close library"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"closeLibrary"}];
    } else if ([q containsString:@"merge event"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"mergeEvents"}];
    } else if ([q containsString:@"delete generated"] || [q containsString:@"free space"] || [q containsString:@"free up"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"deleteGeneratedFiles"}];
    } else if ([q containsString:@"delete render"] || [q containsString:@"clear cache"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"deleteRenderFiles"}];
    } else if ([q containsString:@"import media"] || [q containsString:@"import file"] || [q containsString:@"add files"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"importMedia"}];
    } else if ([q containsString:@"new project"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"newProject"}];
    } else if ([q containsString:@"new event"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"newEvent"}];
    } else if ([q containsString:@"consolidate"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"consolidateMedia"}];
    } else if ([q containsString:@"transcode"] || [q containsString:@"proxy"] || [q containsString:@"optimiz"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"transcodeMedia"}];
    }
    // ── Reveal / Find ──
    else if ([q containsString:@"reveal"] && [q containsString:@"finder"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"revealInFinder"}];
    } else if ([q containsString:@"show in finder"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"revealInFinder"}];
    } else if ([q containsString:@"find and replace"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"findAndReplaceTitle"}];
    } else if ([q containsString:@"search"] || [q containsString:@"find text"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"find"}];
    }
    // ── Clip operations ──
    else if ([q containsString:@"lift"] && [q containsString:@"storyline"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"liftFromPrimaryStoryline"}];
    } else if ([q containsString:@"overwrite"] && [q containsString:@"primary"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"overwriteToPrimaryStoryline"}];
    } else if ([q containsString:@"break apart"] || [q containsString:@"ungroup"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"breakApartClipItems"}];
    } else if ([q containsString:@"sync"] && [q containsString:@"clip"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"synchronizeClips"}];
    } else if ([q containsString:@"make unique"] || [q containsString:@"independent cop"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"makeClipsUnique"}];
    } else if ([q containsString:@"rename clip"] || [q containsString:@"rename the clip"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"renameClip"}];
    } else if ([q containsString:@"open in timeline"] || [q containsString:@"dive in"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"openInTimeline"}];
    } else if ([q containsString:@"back to parent"] || [q containsString:@"exit compound"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"backToParent"}];
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKitKeywordFallbackMatchAdvancedEditing(NSString *q, NSMutableArray *actions) {
    // ── View toggles ──
    if ([q containsString:@"inspector"]) {
        if ([q containsString:@"toggle"] || [q containsString:@"show"] || [q containsString:@"hide"] || [q containsString:@"open"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"toggleInspector"}];
        }
    } else if ([q containsString:@"timeline index"] || [q containsString:@"sidebar"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"toggleTimelineIndex"}];
    } else if ([q containsString:@"full screen"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"enterFullScreen"}];
    } else if ([q containsString:@"precision editor"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"togglePrecisionEditor"}];
    } else if ([q containsString:@"audio lane"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"showAudioLanes"}];
    } else if ([q containsString:@"video animation"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"showVideoAnimation"}];
    } else if ([q containsString:@"audio animation"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"showAudioAnimation"}];
    } else if ([q containsString:@"clip height"] || [q containsString:@"clip taller"] || [q containsString:@"clip bigger"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"increaseClipHeight"}];
    } else if ([q containsString:@"clip shorter"] || [q containsString:@"clip smaller"] || [q containsString:@"compact"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"decreaseClipHeight"}];
    } else if ([q containsString:@"waveform"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"toggleClipAppearanceAudioWaveformsAction"}];
    }
    // ── Speed extras ──
    else if ([q containsString:@"speed ramp"] || [q containsString:@"ramp"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        if ([q containsString:@"from zero"] || [q containsString:@"from freeze"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"retimeSpeedRampFromZero"}];
        } else {
            [actions addObject:@{@"type": @"timeline", @"action": @"retimeSpeedRampToZero"}];
        }
    } else if ([q containsString:@"optical flow"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"retimeOpticalFlow"}];
    } else if ([q containsString:@"frame blending"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"retimeFrameBlending"}];
    } else if ([q containsString:@"instant replay"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"retimeInstantReplayHalf"}];
    }
    // ── Transform / Spatial ──
    else if ([q containsString:@"transform"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"showTransformControls"}];
    } else if ([q containsString:@"crop"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"showCropControls"}];
    } else if ([q containsString:@"distort"] || [q containsString:@"corner pin"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"showDistortControls"}];
    }
    // ── Magnetic mask ──
    else if ([q containsString:@"magnetic mask"] || [q containsString:@"object mask"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"addMagneticMask"}];
    } else if ([q containsString:@"smart conform"] || [q containsString:@"auto reframe"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"selectClipAtPlayhead"}];
        [actions addObject:@{@"type": @"timeline", @"action": @"autoReframe"}];
    }
    // ── Keywords ──
    else if ([q containsString:@"keyword"]) {
        if ([q containsString:@"remove all"] || [q containsString:@"clear"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"removeAllKeywords"}];
        } else if ([q containsString:@"editor"] || [q containsString:@"show"] || [q containsString:@"open"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"showKeywordEditor"}];
        }
    }
    // ── Voiceover ──
    else if ([q containsString:@"voiceover"] || [q containsString:@"voice over"] || [q containsString:@"narrat"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"recordVoiceover"}];
    }
    // ── Background tasks ──
    else if ([q containsString:@"background task"]) {
        [actions addObject:@{@"type": @"timeline", @"action": @"backgroundTasks"}];
    }
    // ── Roles ──
    else if ([q containsString:@"role"]) {
        if ([q containsString:@"edit"] || [q containsString:@"manage"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"editRoles"}];
        } else {
            [actions addObject:@{@"type": @"timeline", @"action": @"showRoleEditor"}];
        }
    }
    // ── Auditions ──
    else if ([q containsString:@"audition"]) {
        if ([q containsString:@"finalize"] || [q containsString:@"commit"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"finalizeAudition"}];
        } else if ([q containsString:@"next"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"nextAuditionPick"}];
        } else if ([q containsString:@"prev"]) {
            [actions addObject:@{@"type": @"timeline", @"action": @"previousAuditionPick"}];
        } else {
            [actions addObject:@{@"type": @"timeline", @"action": @"createAudition"}];
        }
    } else {
        return NO;
    }
    return YES;
}

static BOOL SpliceKitKeywordFallbackMatchEffects(NSString *q, NSMutableArray *actions) {
    // ── Effects (by keyword) ──
    if ([q containsString:@"luma keyer"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Luma Keyer"}];
    } else if ([q containsString:@"keyer"] || [q containsString:@"green screen"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Green Screen Keyer"}];
    } else if ([q containsString:@"blur"] || [q containsString:@"gaussian"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Gaussian Blur"}];
    } else if ([q containsString:@"vignette"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Vignette"}];
    } else if ([q containsString:@"sharpen"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Sharpen"}];
    } else if ([q containsString:@"stabiliz"] || [q containsString:@"camera shake"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Stabilization"}];
    } else if ([q containsString:@"rolling shutter"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Rolling Shutter"}];
    } else if ([q containsString:@"noise reduction"] || [q containsString:@"denoise"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Noise Reduction"}];
    } else if ([q containsString:@"black and white"] || [q containsString:@"b&w"] || [q containsString:@"monochrome"] || [q containsString:@"grayscale"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Black & White"}];
    } else if ([q containsString:@"sepia"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Sepia"}];
    } else if ([q containsString:@"aged film"] || [q containsString:@"old film"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Aged Film"}];
    } else if ([q containsString:@"film grain"] || [q containsString:@"grain"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Film Grain"}];
    } else if ([q containsString:@"bloom"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Bloom"}];
    } else if ([q containsString:@"glow"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Glow"}];
    } else if ([q containsString:@"letterbox"] || [q containsString:@"cinema bar"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Letterbox"}];
    } else if ([q containsString:@"drop shadow"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Drop Shadow"}];
    } else if ([q containsString:@"lens flare"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Lens Flare"}];
    } else if ([q containsString:@"light ray"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Light Rays"}];
    } else if ([q containsString:@"tilt"] && [q containsString:@"shift"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Tilt-Shift"}];
    } else if ([q containsString:@"flip"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Flipped"}];
    } else if ([q containsString:@"invert"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Invert"}];
    } else if ([q containsString:@"posterize"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Posterize"}];
    } else if ([q containsString:@"pixelat"] || [q containsString:@"pixellat"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Pixellate"}];
    } else if ([q containsString:@"underwater"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Underwater"}];
    } else if ([q containsString:@"night vision"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Night Vision"}];
    } else if ([q containsString:@"x-ray"] || [q containsString:@"xray"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"X-Ray"}];
    } else if ([q containsString:@"bad tv"] || [q containsString:@"static"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Bad TV"}];
    } else if ([q containsString:@"earthquake"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Earthquake"}];
    } else if ([q containsString:@"fisheye"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Fisheye"}];
    } else if ([q containsString:@"kaleidoscope"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Kaleidoscope"}];
    } else if ([q containsString:@"vintage"] || [q containsString:@"retro look"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Vintage"}];
    } else if ([q containsString:@"broadcast safe"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Broadcast Safe"}];
    } else if ([q containsString:@"custom lut"] || [q containsString:@"apply lut"]) {
        [actions addObject:@{@"type": @"effect", @"name": @"Custom LUT"}];
    } else {
        return NO;
    }
    return YES;
}

void SpliceKitKeywordFallbackAppendAdvancedActions(NSString *q, NSMutableArray *actions) {
    if (SpliceKitKeywordFallbackMatchMediaAndProject(q, actions) ||
        SpliceKitKeywordFallbackMatchAdvancedEditing(q, actions)) return;
    SpliceKitKeywordFallbackMatchEffects(q, actions);
}

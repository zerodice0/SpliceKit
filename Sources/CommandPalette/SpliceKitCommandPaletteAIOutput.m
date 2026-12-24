//
//  SpliceKitCommandPaletteAIOutput.m
//  Normalizes and resolves model-generated actions before execution.
//

#import "SpliceKitCommandPaletteInternal.h"

@implementation SpliceKitCommandPalette (AIOutput)

#pragma mark - Post-Process AI Output
- (NSArray<NSDictionary *> *)postProcessActions:(NSArray *)actions query:(NSString *)query {
    // Known effect names — if the LLM puts these as timeline actions, fix them
    static NSSet *effectNames = nil;
    static NSSet *transitionNames = nil;
    static NSSet *validTimelineActions = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        effectNames = [NSSet setWithArray:@[
            @"Gaussian Blur", @"Zoom Blur", @"Radial Blur", @"Prism Blur", @"Channel Blur", @"Soft Focus",
            @"Sharpen", @"Unsharp Mask", @"Green Screen Keyer", @"Luma Keyer",
            @"Black & White", @"Sepia", @"Tint", @"Negative", @"Color Monochrome",
            @"Vignette", @"Bloom", @"Glow", @"Gloom", @"Aged Film", @"Bad TV", @"Vintage", @"Film Grain",
            @"Underwater", @"Earthquake", @"Fisheye", @"Mirror", @"Kaleidoscope", @"Pixellate",
            @"Light Rays", @"Lens Flare", @"Light Wrap",
            @"Noise Reduction", @"Stabilization", @"Rolling Shutter", @"Broadcast Safe",
            @"Draw Mask", @"Shape Mask", @"Vignette Mask", @"Image Mask",
            @"Drop Shadow", @"Letterbox", @"Flipped", @"Invert", @"Posterize", @"Tilt-Shift",
            @"Custom LUT", @"Bump Map", @"Color Correction", @"Night Vision", @"X-Ray", @"Prism",
        ]];
        transitionNames = [NSSet setWithArray:@[
            @"Cross Dissolve", @"Flow", @"Fade To Color", @"Wipe", @"Push",
            @"Slide", @"Spin", @"Doorway", @"Page Curl", @"Star", @"Band", @"Zoom",
            @"Bloom", @"Mosaic",
        ]];
        validTimelineActions = [NSSet setWithArray:@[
            // Editing basics
            @"blade", @"bladeAll", @"delete", @"cut", @"copy", @"paste", @"undo", @"redo",
            @"selectAll", @"deselectAll", @"selectClipAtPlayhead", @"selectToPlayhead",
            @"pasteAsConnected", @"copyTimecode", @"insertGap", @"insertPlaceholder",
            // Trim
            @"trimToPlayhead", @"extendEditToPlayhead", @"trimStart", @"trimEnd",
            @"joinClips", @"replaceWithGap",
            @"nudgeLeft", @"nudgeRight", @"nudgeLeftBig", @"nudgeRightBig",
            @"nudgeUp", @"nudgeDown",
            @"rollEditLeft", @"rollEditRight", @"slipLeft", @"slipRight",
            @"rippleTrimStartToPlayhead", @"rippleTrimEndToPlayhead",
            // Range / In-Out
            @"setRangeStart", @"setRangeEnd", @"clearRange", @"setClipRange",
            // Navigation
            @"nextEdit", @"previousEdit",
            @"timelineHistoryBack", @"timelineHistoryForward",
            // Markers
            @"addMarker", @"addTodoMarker", @"addChapterMarker", @"deleteMarker",
            @"deleteMarkersInSelection", @"nextMarker", @"previousMarker",
            // Transitions
            @"addTransition",
            // Color
            @"addColorBoard", @"addColorWheels", @"addColorCurves", @"addColorAdjustment",
            @"addHueSaturation", @"addEnhanceLightAndColor", @"balanceColor", @"matchColor",
            @"showColorInspector", @"nextColorEffect", @"previousColorEffect",
            @"resetColorBoard", @"toggleAllColorOff",
            @"addMagneticMask", @"smartConform",
            // Audio
            @"adjustVolumeUp", @"adjustVolumeDown", @"detachAudio",
            @"addChannelEQ", @"enhanceAudio", @"matchAudio",
            @"addAudioFadeIn", @"addAudioFadeOut", @"applyAudioFades",
            @"volumeMute", @"addDefaultAudioEffect",
            @"expandAudio", @"expandAudioComponents",
            // Titles
            @"addBasicTitle", @"addBasicLowerThird",
            // Speed / Retime
            @"retimeNormal", @"retimeFast2x", @"retimeFast4x", @"retimeFast8x", @"retimeFast20x",
            @"retimeSlow50", @"retimeSlow25", @"retimeSlow10", @"retimeReverse", @"retimeHold",
            @"freezeFrame", @"retimeBladeSpeed", @"retimeSpeedRampToZero", @"retimeSpeedRampFromZero",
            @"retimeCustomSpeed", @"retimeInstantReplayHalf", @"retimeInstantReplayQuarter",
            @"retimeReset", @"retimeOpticalFlow", @"retimeFrameBlending", @"retimeFloorFrame",
            // Keyframes
            @"addKeyframe", @"deleteKeyframes", @"removeAllKeyframesFromClip",
            @"nextKeyframe", @"previousKeyframe",
            // Clip operations
            @"solo", @"disable", @"enableDisable", @"createCompoundClip",
            @"breakApartClipItems", @"addAdjustmentClip",
            @"liftFromPrimaryStoryline", @"overwriteToPrimaryStoryline",
            @"connectClipToPrimaryStoryline", @"createStoryline",
            @"collapseToConnectedStoryline", @"collapseToClip",
            @"synchronizeClips", @"makeClipsUnique", @"renameClip",
            @"addToSoloedClips", @"openInTimeline", @"backToParent",
            // Auditions
            @"createAudition", @"finalizeAudition", @"nextAuditionPick", @"previousAuditionPick",
            // Multicam
            @"createMulticamClip",
            @"switchAngle01", @"switchAngle02", @"switchAngle03", @"switchAngle04",
            @"cutAndSwitchAngle01", @"cutAndSwitchAngle02", @"cutAndSwitchAngle03", @"cutAndSwitchAngle04",
            // Captions
            @"addCaption", @"splitCaption", @"resolveOverlaps", @"duplicateCaption", @"importCaptions",
            // Effects
            @"removeEffects", @"pasteEffects", @"pasteAttributes", @"removeAttributes", @"copyAttributes",
            @"resetAllParameters", @"toggleSelectedEffectsOff", @"addDefaultVideoEffect",
            @"autoReframe", @"addVideoGenerator",
            // Transform
            @"showTransformControls", @"showCropControls", @"showDistortControls",
            // Rating
            @"favorite", @"reject", @"unrate",
            @"rateAsFavorite", @"rateAsReject", @"removeRating", @"removeAllRatings",
            @"hideClip",
            // View / UI
            @"zoomToFit", @"zoomIn", @"zoomOut", @"verticalZoomToFit", @"zoomToSamples",
            @"toggleSnapping", @"toggleSkimming", @"toggleClipSkimming", @"toggleAudioSkimming",
            @"toggleInspector", @"toggleTimeline", @"toggleTimelineIndex", @"toggleInspectorHeight",
            @"toggleEventViewer",
            @"showVideoAnimation", @"showAudioAnimation", @"soloAnimation",
            @"showTrackingEditor", @"showCinematicEditor", @"showMagneticMaskEditor",
            @"enableBeatDetection", @"togglePrecisionEditor",
            @"showAudioLanes", @"expandSubroles", @"showDuplicateRanges", @"showKeywordEditor",
            @"beatDetectionGrid", @"timelineScrolling", @"enterFullScreen",
            @"toggleDuplicateDetection",
            @"increaseClipHeight", @"decreaseClipHeight",
            @"showClipNames", @"toggleClipAppearanceAudioWaveformsAction",
            // Render / Export
            @"renderSelection", @"renderAll", @"deleteRenderFiles",
            @"analyzeAndFix", @"exportXML", @"shareSelection",
            // Project / Library
            @"duplicateProject", @"snapshotProject", @"projectProperties", @"libraryProperties",
            @"closeLibrary", @"mergeEvents", @"deleteGeneratedFiles",
            @"newProject", @"newEvent", @"importMedia", @"showProjectProperties",
            @"consolidateMedia", @"transcodeMedia",
            // Find
            @"find", @"findAndReplaceTitle",
            // Reveal
            @"revealInBrowser", @"revealProjectInBrowser", @"revealInFinder", @"moveToTrash",
            // Keywords
            @"addKeywordGroup1", @"addKeywordGroup2", @"addKeywordGroup3", @"addKeywordGroup4",
            @"addKeywordGroup5", @"addKeywordGroup6", @"addKeywordGroup7",
            @"removeAllKeywords", @"removeAnalysisKeywords",
            // Roles
            @"showRoleEditor", @"editRoles",
            @"assignDefaultVideoRole", @"assignDefaultAudioRole",
            // Window / App
            @"recordVoiceover", @"backgroundTasks", @"showPreferences",
            // Edit modes
            @"connectEditAudio", @"connectEditVideo",
            @"insertEditAudio", @"insertEditVideo",
            @"appendEditAudio", @"appendEditVideo",
            @"overwriteEditAudio", @"overwriteEditVideo",
            @"avEditModeAudio", @"avEditModeVideo", @"avEditModeBoth",
            @"replaceFromStart", @"replaceFromEnd", @"replaceWhole",
            // Navigation go-to
            @"goToInspector", @"goToTimeline", @"goToViewer", @"goToColorBoard",
        ]];
    });

    // Map hallucinated timeline action names to correct effect/transition
    static NSDictionary *hallToEffect = nil;
    static NSDictionary *hallToTransition = nil;
    static dispatch_once_t onceToken2;
    dispatch_once(&onceToken2, ^{
        hallToEffect = @{
            // Blur family
            @"addGaussianBlur": @"Gaussian Blur", @"addBlur": @"Gaussian Blur",
            @"blur": @"Gaussian Blur", @"gaussianBlur": @"Gaussian Blur",
            @"applyBlur": @"Gaussian Blur", @"addSoftFocus": @"Soft Focus",
            @"softFocus": @"Soft Focus", @"addZoomBlur": @"Zoom Blur",
            @"addRadialBlur": @"Radial Blur", @"addPrismBlur": @"Prism Blur",
            @"addChannelBlur": @"Channel Blur",
            // Keyers
            @"addKeyer": @"Green Screen Keyer", @"addLumaKeyer": @"Luma Keyer",
            @"addChromaKeyer": @"Green Screen Keyer", @"chromaKey": @"Green Screen Keyer",
            @"greenScreen": @"Green Screen Keyer", @"removeBackground": @"Green Screen Keyer",
            // Color looks
            @"addVignette": @"Vignette", @"addSharpen": @"Sharpen",
            @"sharpenVideo": @"Sharpen", @"addUnsharpMask": @"Unsharp Mask",
            @"addSepia": @"Sepia", @"sepiaFilter": @"Sepia", @"sepiaTone": @"Sepia",
            @"addBlackAndWhite": @"Black & White", @"blackAndWhite": @"Black & White",
            @"bw": @"Black & White", @"desaturate": @"Black & White", @"grayscale": @"Black & White",
            @"addTint": @"Tint", @"tint": @"Tint",
            @"addNegative": @"Negative", @"negative": @"Negative",
            @"addColorMonochrome": @"Color Monochrome",
            @"addVintage": @"Vintage", @"vintage": @"Vintage", @"retro": @"Vintage",
            // Stylize
            @"addFilmGrain": @"Film Grain", @"filmGrain": @"Film Grain", @"grain": @"Film Grain",
            @"addAgedFilm": @"Aged Film", @"agedFilm": @"Aged Film", @"oldFilm": @"Aged Film",
            @"addBadTV": @"Bad TV", @"badTV": @"Bad TV", @"staticEffect": @"Bad TV",
            @"addBloom": @"Bloom", @"bloom": @"Bloom",
            @"addGlow": @"Glow", @"glow": @"Glow",
            @"addGloom": @"Gloom", @"gloom": @"Gloom",
            // Distortion
            @"addUnderwater": @"Underwater", @"underwater": @"Underwater",
            @"addEarthquake": @"Earthquake", @"earthquake": @"Earthquake", @"shake": @"Earthquake",
            @"addFisheye": @"Fisheye", @"fisheye": @"Fisheye",
            @"addMirror": @"Mirror", @"mirror": @"Mirror",
            @"addKaleidoscope": @"Kaleidoscope", @"kaleidoscope": @"Kaleidoscope",
            // Pixelate / Mosaic
            @"addPixellate": @"Pixellate", @"pixelate": @"Pixellate", @"mosaic": @"Pixellate",
            @"addPosterize": @"Posterize", @"posterize": @"Posterize",
            // Light
            @"addLightRays": @"Light Rays", @"lightRays": @"Light Rays", @"godRays": @"Light Rays",
            @"addLensFlare": @"Lens Flare", @"lensFlare": @"Lens Flare",
            @"addLightWrap": @"Light Wrap", @"lightWrap": @"Light Wrap",
            // Correction / Fix
            @"stabilize": @"Stabilization", @"addStabilization": @"Stabilization",
            @"stabilizeVideo": @"Stabilization", @"reduceShake": @"Stabilization",
            @"addNoiseReduction": @"Noise Reduction", @"noiseReduction": @"Noise Reduction",
            @"reduceNoise": @"Noise Reduction", @"denoise": @"Noise Reduction",
            @"addRollingShutter": @"Rolling Shutter", @"fixRollingShutter": @"Rolling Shutter",
            @"addBroadcastSafe": @"Broadcast Safe",
            // Masks
            @"addDrawMask": @"Draw Mask", @"drawMask": @"Draw Mask",
            @"addShapeMask": @"Shape Mask", @"shapeMask": @"Shape Mask",
            @"addImageMask": @"Image Mask",
            // Other
            @"addLetterbox": @"Letterbox", @"letterbox": @"Letterbox", @"cinemaScope": @"Letterbox",
            @"addDropShadow": @"Drop Shadow", @"dropShadow": @"Drop Shadow", @"shadow": @"Drop Shadow",
            @"addFlipped": @"Flipped", @"flip": @"Flipped", @"flipHorizontal": @"Flipped",
            @"flipVertical": @"Flipped", @"mirrorHorizontal": @"Flipped",
            @"addInvert": @"Invert", @"invertColors": @"Invert", @"invert": @"Invert",
            @"addTiltShift": @"Tilt-Shift", @"tiltShift": @"Tilt-Shift", @"miniature": @"Tilt-Shift",
            @"addCustomLUT": @"Custom LUT", @"lut": @"Custom LUT", @"applyLUT": @"Custom LUT",
            @"addBumpMap": @"Bump Map",
            @"addColorCorrection": @"Color Correction",
            @"addNightVision": @"Night Vision", @"nightVision": @"Night Vision",
            @"addXRay": @"X-Ray", @"xray": @"X-Ray",
            @"addPrism": @"Prism", @"prism": @"Prism",
            @"blendVideo": @"Flipped",
        };
        hallToTransition = @{
            @"crossDissolve": @"Cross Dissolve", @"addCrossDissolve": @"Cross Dissolve",
            @"dissolve": @"Cross Dissolve",
            @"flow": @"Flow", @"addFlow": @"Flow",
            @"fadeToColor": @"Fade To Color", @"fadeToBlack": @"Fade To Color",
            @"fade": @"Fade To Color", @"addFade": @"Fade To Color",
            @"wipe": @"Wipe", @"addWipe": @"Wipe",
            @"push": @"Push", @"addPush": @"Push",
            @"slide": @"Slide", @"addSlide": @"Slide",
            @"spin": @"Spin", @"addSpin": @"Spin",
            @"pageCurl": @"Page Curl", @"addPageCurl": @"Page Curl",
            @"star": @"Star", @"addStar": @"Star",
            @"zoom": @"Zoom", @"addZoom": @"Zoom",
            @"band": @"Band", @"addBand": @"Band",
            @"doorway": @"Doorway", @"addDoorway": @"Doorway",
            @"addMosaic": @"Mosaic",
        };
    });

    NSMutableArray *result = [NSMutableArray array];

    for (NSDictionary *item in actions) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSMutableDictionary *act = [item mutableCopy];
        [act removeObjectsForKeys:[act allKeysForObject:NSNull.null]];

        NSString *type = SpliceKit_jsonString(act[@"type"] ?: @"timeline");
        NSString *action = SpliceKit_jsonString(act[@"action"]);
        NSString *name = SpliceKit_jsonString(act[@"name"]);
        if (!type.length || (act[@"action"] && !action) || (act[@"name"] && !name)) continue;

        NSMutableDictionary *fixed = act;

        // Fix 1: timeline action with "name" field that matches a transition name
        if ([type isEqualToString:@"timeline"] && [action isEqualToString:@"addTransition"] && name) {
            if ([transitionNames containsObject:name]) {
                fixed = [@{@"type": @"transition", @"name": name} mutableCopy];
                SpliceKit_log(@"[AppleAI-fix] timeline.addTransition(%@) -> transition(%@)", name, name);
            }
        }
        // Fix 2: timeline action with "name" field that matches an effect name
        else if ([type isEqualToString:@"timeline"] && name) {
            NSString *effectName = FCPPaletteEffectName(name);
            if ([effectNames containsObject:effectName]) {
                fixed = [@{@"type": @"effect", @"name": effectName} mutableCopy];
                SpliceKit_log(@"[AppleAI-fix] timeline.%@(name=%@) -> effect(%@)", action, name, effectName);
            }
        }
        // Fix 3: timeline action whose action name IS an effect name
        else if ([type isEqualToString:@"timeline"] && action && [effectNames containsObject:FCPPaletteEffectName(action)]) {
            NSString *effectName = FCPPaletteEffectName(action);
            fixed = [@{@"type": @"effect", @"name": effectName} mutableCopy];
            SpliceKit_log(@"[AppleAI-fix] timeline.action(%@) -> effect(%@)", action, effectName);
        }
        // Fix 4: hallucinated timeline action name maps to an effect
        else if ([type isEqualToString:@"timeline"] && action && hallToEffect[action]) {
            NSString *effectName = hallToEffect[action];
            fixed = [@{@"type": @"effect", @"name": effectName} mutableCopy];
            SpliceKit_log(@"[AppleAI-fix] timeline.%@ -> effect(%@)", action, effectName);
        }
        // Fix 5: hallucinated timeline action name maps to a transition
        else if ([type isEqualToString:@"timeline"] && action && hallToTransition[action]) {
            NSString *transName = hallToTransition[action];
            fixed = [@{@"type": @"transition", @"name": transName} mutableCopy];
            SpliceKit_log(@"[AppleAI-fix] timeline.%@ -> transition(%@)", action, transName);
        }
        // Fix 6: invalid action type (e.g. "audio" instead of "timeline")
        else if (![type isEqualToString:@"timeline"] && ![type isEqualToString:@"playback"]
                 && ![type isEqualToString:@"seek"] && ![type isEqualToString:@"effect"]
                 && ![type isEqualToString:@"transition"] && ![type isEqualToString:@"repeat_pattern"]
                 && ![type isEqualToString:@"scene_detect"] && ![type isEqualToString:@"scene_markers"]) {
            // Try to map the action to a valid timeline action
            if (action && [validTimelineActions containsObject:action]) {
                fixed[@"type"] = @"timeline";
                SpliceKit_log(@"[AppleAI-fix] %@.%@ -> timeline.%@", type, action, action);
            } else if (action && hallToEffect[action]) {
                fixed = [@{@"type": @"effect", @"name": hallToEffect[action]} mutableCopy];
            }
        }
        // Fix 7: playback action that should be timeline (e.g. detachAudio in playback)
        else if ([type isEqualToString:@"playback"] && action && [validTimelineActions containsObject:action]) {
            if (![@[@"playPause", @"goToStart", @"goToEnd", @"nextFrame", @"prevFrame", @"nextFrame10", @"prevFrame10", @"playAroundCurrent"] containsObject:action]) {
                fixed[@"type"] = @"timeline";
                SpliceKit_log(@"[AppleAI-fix] playback.%@ -> timeline.%@", action, action);
            }
        }
        // Fix 7b: "pause" or "play" as playback action -> playPause
        else if ([type isEqualToString:@"playback"] && ([action isEqualToString:@"pause"] || [action isEqualToString:@"play"])) {
            fixed[@"action"] = @"playPause";
            SpliceKit_log(@"[AppleAI-fix] playback.%@ -> playback.playPause", action);
        }

        if (!FCPPaletteActionIsValid(fixed)) continue;

        // Fix 8: drop invalid timeline actions (not in known set and not a hallucination we mapped)
        if ([(fixed[@"type"] ?: @"timeline") isEqualToString:@"timeline"] &&
            ![validTimelineActions containsObject:fixed[@"action"]]) {
            SpliceKit_log(@"[AppleAI-fix] dropping invalid timeline.%@", fixed[@"action"]);
            continue; // skip this action entirely
        }

        [result addObject:fixed];
    }

    // Fix 9: limit to 10 actions max to prevent over-generation
    if (result.count > 10) {
        SpliceKit_log(@"[AppleAI-fix] trimming %lu actions to 10", (unsigned long)result.count);
        result = [[result subarrayWithRange:NSMakeRange(0, 10)] mutableCopy];
    }

    // Fix 10: deduplicate consecutive identical actions (except seek)
    NSMutableArray *deduped = [NSMutableArray array];
    NSDictionary *prev = nil;
    for (NSDictionary *act in result) {
        if (prev && [act isEqualToDictionary:prev] && ![act[@"type"] isEqualToString:@"seek"]) {
            SpliceKit_log(@"[AppleAI-fix] dedup: skipping duplicate %@.%@", act[@"type"], act[@"action"] ?: act[@"name"]);
            continue;
        }
        [deduped addObject:act];
        prev = act;
    }

    // Fix 11: if AI returned garbage but we have good keyword fallback, prefer it
    if (deduped.count == 0) {
        NSArray *fallback = [self keywordFallback:query];
        if (fallback.count > 0) {
            SpliceKit_log(@"[AppleAI-fix] all actions filtered, using keyword fallback (%lu)", (unsigned long)fallback.count);
            return fallback;
        }
    }

    // Fix 12: if query clearly matches an effect/transition keyword but AI returned none,
    // supplement with keyword fallback. This catches cases where the model returns valid
    // but wrong actions (e.g. addColorBoard for "add vignette").
    if (deduped.count > 0) {
        NSArray *fallback = [self keywordFallback:query];
        if (fallback.count > 0) {
            BOOL hasEffect = NO, hasTransition = NO;
            for (NSDictionary *a in deduped) {
                if ([a[@"type"] isEqualToString:@"effect"]) hasEffect = YES;
                if ([a[@"type"] isEqualToString:@"transition"]) hasTransition = YES;
            }
            BOOL fallbackHasEffectOrTransition = NO;
            for (NSDictionary *a in fallback) {
                if ([a[@"type"] isEqualToString:@"effect"] || [a[@"type"] isEqualToString:@"transition"]) {
                    fallbackHasEffectOrTransition = YES;
                    break;
                }
            }
            if (!hasEffect && !hasTransition && fallbackHasEffectOrTransition) {
                SpliceKit_log(@"[AppleAI-fix] AI missed effect/transition, using keyword fallback instead");
                return fallback;
            }
            // Fix 12b: if AI returned 3+ unrelated actions (hallucination) but keyword fallback
            // gives a clean 1-2 action answer, prefer the fallback. The on-device model often
            // hallucinates multi-action sequences for simple commands.
            if (deduped.count >= 3 && fallback.count <= 2) {
                SpliceKit_log(@"[AppleAI-fix] AI hallucinated %lu actions, keyword fallback has %lu — preferring fallback",
                              (unsigned long)deduped.count, (unsigned long)fallback.count);
                return fallback;
            }
        }
    }

    return deduped;
}

@end

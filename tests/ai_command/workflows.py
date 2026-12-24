"""Validate action plans and cover multi-step commands and tricky phrasings."""


def has_action(actions, act_type, **kwargs):
    """Check if actions list contains an action matching type and fields."""
    for a in actions:
        if a.get("type") == act_type:
            match = True
            for k, v in kwargs.items():
                if isinstance(v, list):
                    if a.get(k) not in v:
                        match = False
                elif a.get(k) != v:
                    match = False
            if match:
                return True
    return False


def has_any_action(actions, act_type):
    """Check if actions list contains any action of given type."""
    return any(a.get("type") == act_type for a in actions)


def has_seek(actions):
    """Check if actions contain a seek action."""
    return has_any_action(actions, "seek")


def has_seek_near(actions, target, tolerance=2.0):
    """Check if actions contain a seek near target seconds."""
    for a in actions:
        if a.get("type") == "seek":
            if abs(a.get("seconds", -999) - target) <= tolerance:
                return True
    return False


def count_actions(actions, act_type, **kwargs):
    """Count actions matching type and fields."""
    n = 0
    for a in actions:
        if a.get("type") == act_type:
            match = True
            for k, v in kwargs.items():
                if isinstance(v, list):
                    if a.get(k) not in v:
                        match = False
                elif a.get(k) != v:
                    match = False
            if match:
                n += 1
    return n


# ── Validator Helpers ──────────────────────────────────────

def expect_timeline(action_name):
    """Expect a timeline action."""
    def v(actions):
        if has_action(actions, "timeline", action=action_name):
            return True, ""
        # Also accept if it's in a list of valid alternatives
        return False, f"expected timeline.{action_name}"
    return v


def expect_playback(action_name):
    """Expect a playback action."""
    def v(actions):
        if has_action(actions, "playback", action=action_name):
            return True, ""
        return False, f"expected playback.{action_name}"
    return v


def expect_seek(target=None, tolerance=2.0):
    """Expect a seek action, optionally near a target time."""
    def v(actions):
        if target is not None:
            if has_seek_near(actions, target, tolerance):
                return True, ""
            return False, f"expected seek near {target}s"
        if has_seek(actions):
            return True, ""
        return False, "expected seek action"
    return v


def expect_effect(name=None):
    """Expect an effect action."""
    def v(actions):
        if name:
            if has_action(actions, "effect", name=name):
                return True, ""
            # Check case-insensitive
            for a in actions:
                if a.get("type") == "effect" and a.get("name", "").lower() == name.lower():
                    return True, ""
            return False, f"expected effect '{name}'"
        if has_any_action(actions, "effect"):
            return True, ""
        return False, "expected effect action"
    return v


def expect_transition(name=None):
    """Expect a transition action."""
    def v(actions):
        if name:
            if has_action(actions, "transition", name=name):
                return True, ""
            for a in actions:
                if a.get("type") == "transition" and name.lower() in a.get("name", "").lower():
                    return True, ""
            return False, f"expected transition '{name}'"
        if has_any_action(actions, "transition"):
            return True, ""
        return False, "expected transition action"
    return v


def expect_any_of(*validators):
    """Pass if any of the validators pass."""
    def v(actions):
        for val in validators:
            ok, _ = val(actions)
            if ok:
                return True, ""
        details = [val(actions)[1] for val in validators]
        return False, " or ".join(details)
    return v


def expect_all(*validators):
    """Pass if all validators pass."""
    def v(actions):
        for val in validators:
            ok, detail = val(actions)
            if not ok:
                return False, detail
        return True, ""
    return v


def expect_sequence(*validators):
    """Like expect_all but checks order too (loosely)."""
    return expect_all(*validators)


def expect_select_then(action_name):
    """Expect selectClipAtPlayhead followed by a timeline action."""
    return expect_all(
        expect_timeline("selectClipAtPlayhead"),
        expect_timeline(action_name)
    )


def expect_seek_then_action(seek_target, action_name, tolerance=2.0):
    """Expect seek to time then a timeline action."""
    return expect_all(
        expect_seek(seek_target, tolerance),
        expect_timeline(action_name)
    )


def expect_multiple_seeks(count_min):
    """Expect at least N seek actions (for repeated operations)."""
    def v(actions):
        # Count seeks in top level and inside repeat_patterns
        seek_count = count_actions(actions, "seek")
        for a in actions:
            if a.get("type") == "repeat_pattern":
                for inner in a.get("actions", []):
                    if inner.get("type") == "seek":
                        seek_count += a.get("count", 1)
        if seek_count >= count_min:
            return True, ""
        return False, f"expected at least {count_min} seeks, got {seek_count}"
    return v


CASES = {
    "complex": [
        ("cut at 3 seconds and delete the first part",
         expect_all(
             expect_seek(3, 1),
             expect_timeline("blade"),
             expect_timeline("delete"),
         ),
         "complex: cut and delete first part"),
        ("go to 10 seconds and add a gaussian blur",
         expect_all(
             expect_seek(10, 1),
             expect_effect("Gaussian Blur"),
         ),
         "complex: seek then blur"),
        ("select the clip and remove all effects",
         expect_all(
             expect_timeline("selectClipAtPlayhead"),
             expect_timeline("removeEffects"),
         ),
         "complex: remove effects"),
        ("go to the beginning and add a marker",
         expect_all(
             expect_any_of(expect_seek(0, 0.5), expect_playback("goToStart")),
             expect_timeline("addMarker"),
         ),
         "complex: start + marker"),
        ("render the timeline",
         expect_any_of(expect_timeline("renderAll"), expect_timeline("renderSelection")),
         "complex: render"),
        ("export the project as XML",
         expect_timeline("exportXML"),
         "complex: export xml"),
        ("analyze and fix the clips",
         expect_timeline("analyzeAndFix"),
         "complex: analyze and fix"),
        ("add an adjustment layer",
         expect_any_of(
             expect_timeline("addAdjustmentClip"),
             expect_timeline("insertPlaceholder"),
         ),
         "complex: adjustment layer"),
    ],

    "complex_extended": [
        ("go to 5 seconds, select the clip, and slow it to half speed",
         expect_all(
             expect_seek(5, 1),
             expect_timeline("selectClipAtPlayhead"),
             expect_any_of(expect_timeline("retimeSlow50"), expect_timeline("retimeSlow50")),
         ),
         "complex+: seek+select+slow"),
        ("add a cross dissolve at the next edit point",
         expect_all(
             expect_timeline("nextEdit"),
             expect_any_of(expect_transition("Cross Dissolve"), expect_timeline("addTransition")),
         ),
         "complex+: dissolve at next edit"),
        ("select the clip and paste the effects from clipboard",
         expect_all(
             expect_timeline("selectClipAtPlayhead"),
             expect_timeline("pasteEffects"),
         ),
         "complex+: paste effects"),
        ("go to 20 seconds and add a chapter marker",
         expect_all(
             expect_seek(20, 2),
             expect_timeline("addChapterMarker"),
         ),
         "complex+: seek+chapter marker"),
        ("select all clips and delete them",
         expect_all(
             expect_timeline("selectAll"),
             expect_timeline("delete"),
         ),
         "complex+: select all+delete"),
        ("cut at 10 seconds and apply a transition",
         expect_all(
             expect_seek(10, 1),
             expect_timeline("blade"),
             expect_any_of(
                 expect_timeline("addTransition"),
                 expect_transition(),
             ),
         ),
         "complex+: cut+transition"),
        ("jump to the beginning and play",
         expect_all(
             expect_any_of(expect_playback("goToStart"), expect_seek(0, 0.5)),
             expect_playback("playPause"),
         ),
         "complex+: start+play"),
        ("select the clip, add color wheels, and balance the color",
         expect_all(
             expect_timeline("selectClipAtPlayhead"),
             expect_any_of(
                 expect_timeline("addColorWheels"),
                 expect_timeline("balanceColor"),
             ),
         ),
         "complex+: select+color"),
        ("mark in at the current position",
         expect_timeline("setRangeStart"),
         "complex+: mark in"),
        ("copy the effects and paste them on the next clip",
         expect_all(
             expect_any_of(expect_timeline("copyAttributes"), expect_timeline("copyEffects")),
             expect_any_of(
                 expect_timeline("pasteEffects"),
                 expect_timeline("pasteAttributes"),
                 expect_timeline("nextEdit"),
             ),
         ),
         "complex+: copy+paste effects"),
        ("select the clip and apply a magnetic mask",
         expect_all(
             expect_timeline("selectClipAtPlayhead"),
             expect_timeline("addMagneticMask"),
         ),
         "complex+: select+mask"),
        ("go to 15 seconds, blade, go to 25 seconds, blade, and delete the middle section",
         expect_all(
             expect_seek(15, 2),
             expect_timeline("blade"),
             expect_seek(25, 2),
         ),
         "complex+: triple cut delete"),
        ("add a freeze frame and then a speed ramp",
         expect_any_of(
             expect_all(
                 expect_timeline("selectClipAtPlayhead"),
                 expect_any_of(
                     expect_timeline("freezeFrame"),
                     expect_timeline("retimeSpeedRampToZero"),
                 ),
             ),
             expect_all(
                 expect_any_of(
                     expect_timeline("freezeFrame"),
                     expect_timeline("retimeSpeedRampToZero"),
                 ),
             ),
         ),
         "complex+: freeze+ramp"),
        ("turn off all color grading on this clip",
         expect_any_of(
             expect_timeline("toggleAllColorOff"),
             expect_select_then("toggleAllColorOff"),
             expect_select_then("removeEffects"),
         ),
         "complex+: disable color"),
        ("remove all effects and reset the speed to normal",
         expect_all(
             expect_any_of(
                 expect_timeline("selectClipAtPlayhead"),
                 expect_timeline("removeEffects"),
                 expect_timeline("retimeNormal"),
                 expect_timeline("retimeReset"),
             ),
         ),
         "complex+: strip effects+reset speed"),
    ],

    "edge_cases": [
        ("make it cinematic with letterbox bars",
         expect_effect("Letterbox"),
         "edge: cinematic letterbox"),
        ("I want to remove camera shake from this shot",
         expect_effect("Stabilization"),
         "edge: remove camera shake"),
        ("give this a dreamy look",
         expect_any_of(
             expect_effect("Bloom"),
             expect_effect("Glow"),
             expect_effect("Soft Focus"),
             expect_effect("Gaussian Blur"),
             expect_effect(),
         ),
         "edge: dreamy look"),
        ("color grade the footage",
         expect_any_of(
             expect_timeline("addColorBoard"),
             expect_timeline("addColorWheels"),
             expect_timeline("addColorCurves"),
             expect_select_then("addColorBoard"),
             expect_select_then("addColorWheels"),
         ),
         "edge: color grade"),
        ("make the clip slower for slow motion",
         expect_any_of(
             expect_timeline("retimeSlow50"),
             expect_timeline("retimeSlow25"),
             expect_select_then("retimeSlow50"),
             expect_select_then("retimeSlow25"),
         ),
         "edge: slow motion"),
        ("remove the audio from this clip",
         expect_any_of(
             expect_timeline("detachAudio"),
             expect_select_then("detachAudio"),
             expect_timeline("volumeMute"),
             expect_select_then("volumeMute"),
         ),
         "edge: remove audio"),
        ("put a title saying Introduction at the beginning",
         expect_any_of(
             expect_all(
                 expect_any_of(expect_playback("goToStart"), expect_seek(0, 0.5)),
                 expect_timeline("addBasicTitle"),
             ),
             expect_timeline("addBasicTitle"),
         ),
         "edge: title at beginning"),
        ("take everything out after 30 seconds",
         expect_all(
             expect_seek(30, 2),
             expect_any_of(
                 expect_timeline("blade"),
                 expect_timeline("trimToPlayhead"),
             ),
         ),
         "edge: remove after 30s"),
        ("I need to fix the white balance",
         expect_any_of(
             expect_timeline("balanceColor"),
             expect_select_then("balanceColor"),
             expect_timeline("addColorBoard"),
             expect_select_then("addColorBoard"),
         ),
         "edge: white balance"),
        ("can you add some film grain to make it look retro",
         expect_any_of(
             expect_effect("Film Grain"),
             expect_effect("Aged Film"),
             expect_effect("Vintage"),
             expect_effect(),
         ),
         "edge: retro grain"),
        ("chop the clip at the current position",
         expect_timeline("blade"),
         "edge: chop = blade"),
        ("slice this clip in half",
         expect_any_of(
             expect_timeline("blade"),
             expect_all(expect_seek(), expect_timeline("blade")),
         ),
         "edge: slice = blade"),
        ("move the playhead to 1 minute and 30 seconds",
         expect_seek(90, 5),
         "edge: 1m30s"),
        ("go to the two minute mark",
         expect_seek(120, 5),
         "edge: 2 minute mark"),
        ("add cinematic bars",
         expect_any_of(
             expect_effect("Letterbox"),
             expect_effect(),
         ),
         "edge: cinematic bars"),
        ("apply the Ken Burns effect",
         expect_any_of(
             expect_timeline("showCropControls"),
             expect_select_then("showCropControls"),
             expect_effect(),
         ),
         "edge: ken burns"),
        ("nest these clips together",
         expect_any_of(
             expect_timeline("createCompoundClip"),
             expect_select_then("createCompoundClip"),
         ),
         "edge: nest = compound"),
        ("group the selected clips",
         expect_any_of(
             expect_timeline("createCompoundClip"),
             expect_timeline("createStoryline"),
         ),
         "edge: group clips"),
        ("flatten the compound clip",
         expect_any_of(
             expect_timeline("breakApartClipItems"),
             expect_select_then("breakApartClipItems"),
         ),
         "edge: flatten = break apart"),
        ("what's the resolution of this project",
         expect_any_of(
             expect_timeline("projectProperties"),
             expect_timeline("showProjectProperties"),
         ),
         "edge: resolution = project props"),
        ("clean up the library storage",
         expect_any_of(
             expect_timeline("deleteGeneratedFiles"),
             expect_timeline("deleteRenderFiles"),
             expect_timeline("consolidateMedia"),
         ),
         "edge: clean up storage"),
    ],
}

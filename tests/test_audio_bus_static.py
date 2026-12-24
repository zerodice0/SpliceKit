#!/usr/bin/env python3
import unittest
from pathlib import Path


SOURCES = Path(__file__).resolve().parents[1] / "Sources"
SERVER = (
    "Server/SpliceKitMixerBusEffects.m",
    "Server/SpliceKitMixerBusEffectsInstances.m",
    "Server/SpliceKitMixerBusEffectsManaged.m",
    "Server/SpliceKitMixerRPC.m",
    "Server/SpliceKitMixerRPCMetering.m",
    "Server/SpliceKitMixerClips.m",
    "Server/SpliceKitMixerBusRPC.m",
    "Server/SpliceKitMixerBusRPCMutation.m",
)
MIXER_PANEL = (
    "MixerPanel/SpliceKitMixerPanelInternal.h",
    "MixerPanel/SpliceKitMixerPanel.m",
    "MixerPanel/SpliceKitMixerPanelState.m",
    "MixerPanel/SpliceKitMixerPanelFaders.m",
    "MixerPanel/SpliceKitMixerPanelEffects.m",
    "MixerPanel/SpliceKitMixerPanelVolume.m",
)


def source(paths):
    return "\n".join((SOURCES / path).read_text(encoding="utf-8") for path in paths)


def function_body(text, name):
    search_from = 0
    while True:
        start = text.index(name, search_from)
        brace = text.index("{", start)
        semicolon = text.find(";", start, brace)
        if semicolon == -1:
            break
        search_from = start + len(name)

    depth = 0
    for index in range(brace, len(text)):
        char = text[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return text[brace + 1:index]
    raise AssertionError(f"Could not find body for {name}")


class AudioBusStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = source(SERVER)
        cls.panel = source(MIXER_PANEL)

    def test_mixer_get_state_does_not_edit_bus_effects_or_player(self):
        body = function_body(self.server, "SpliceKit_handleMixerGetState")
        self.assertNotIn("SpliceKit_mixerReconcileManagedBusEffects(", body)
        self.assertNotIn("SpliceKit_mixerMutateBusEffects(", body)
        metering = function_body(self.server, "SpliceKit_updateMixerPlayerMetering")
        self.assertNotIn('"_audioPlayer"', metering)

    def test_effect_enable_helper_is_idempotent_inside_timeline_edit(self):
        enable = function_body(self.server, "SpliceKit_mixerSetEffectEnabledInStack")
        read_index = enable.index("currentEnabled == enabled")
        mutation_index = enable.index("objc_msgSend)(effect, setEnabledSel, enabled)")
        self.assertLess(read_index, mutation_index)
        mutation = function_body(self.server, "SpliceKit_mixerMutateBusEffects")
        self.assertLess(mutation.index("SpliceKit_performTimelineEdit("),
                        mutation.index("SpliceKit_mixerSetEffectEnabledInStack("))
        self.assertLess(mutation.index("if (error) return error"),
                        mutation.index("SpliceKit_mixerPostBusEffectsChanged(stack)"))

    def test_managed_bus_entries_are_scoped_to_current_timeline(self):
        body = function_body(self.server, "SpliceKit_mixerNewManagedBusEntry")
        self.assertIn('@"scopeKey": scopeKey ?: @""', body)
        get_state = function_body(self.server, "SpliceKit_handleMixerGetState")
        self.assertIn("SpliceKit_mixerManagedBusScopeKey(sequence, primaryObj)", get_state)
        self.assertIn("SpliceKit_mixerManagedBusEffectSummariesForRole(role, scopeKey)", get_state)

    def test_mixer_get_state_supports_twelve_role_stress_fixture(self):
        get_state = function_body(self.server, "SpliceKit_handleMixerGetState")
        self.assertNotIn("faderIdx >= 10", get_state)
        self.assertIn("params[@\"maxFaders\"]", get_state)
        self.assertIn(": 12", get_state)
        self.assertIn("@\"maxFaders\": @(maxFaders)", get_state)

        self.assertIn("kSpliceKitMixerMaxFaders = 12", self.panel)
        self.assertNotIn("Create 10 faders", self.panel)
        self.assertNotIn("for (NSInteger i = 0; i < 10", self.panel)

    def test_managed_bus_roles_stay_visible_without_current_role_targets(self):
        get_state = function_body(self.server, "SpliceKit_handleMixerGetState")
        self.assertIn("SpliceKit_mixerAddManagedBusRolesToRoleOrder(roleOrder, scopeKey)", get_state)
        managed_index = get_state.index("if (managedBusEffects.count > 0)")
        raw_index = get_state.index("} else if (busTargets.count > 0)")
        self.assertLess(managed_index, raw_index)

    def test_managed_bus_reconcile_tracks_role_target_membership(self):
        reconcile = function_body(self.server, "SpliceKit_mixerReconcileManagedBusEntry")
        self.assertIn("SpliceKit_mixerTrackedBusObjects(entry)", reconcile)
        self.assertIn("SpliceKit_mixerMutateBusEffects(removals, nil)", reconcile)
        self.assertIn("SpliceKit_mixerApplyAudioEffectIDToObjects", reconcile)
        for action in ("SpliceKit_handleMixerApplyBusEffect", "SpliceKit_mixerChangeBusEffect"):
            self.assertIn("SpliceKit_mixerReconcileManagedBusEffects(",
                          function_body(self.server, action))

    def test_managed_effect_identity_does_not_depend_on_rpc_handles(self):
        resolve = function_body(self.server, "SpliceKit_mixerResolveBusInstance")
        self.assertIn("instance.effect", resolve)
        self.assertIn("SpliceKit_mixerIndexOfEffectInStack(stack, effect)", resolve)
        self.assertNotIn("SpliceKit_resolveHandle", resolve)

    def test_managed_bus_index_actions_resolve_display_index_before_raw_stack_index(self):
        helper = function_body(self.server, "SpliceKit_mixerManagedBusEntryForRoleDisplayIndex")
        self.assertIn("SpliceKit_mixerManagedBusEntriesForRoleInScope(role, scopeKey)", helper)
        self.assertIn("(NSUInteger)displayIndex >= scopedEntries.count", helper)

        for name in ("SpliceKit_mixerChangeBusEffect", "SpliceKit_handleMixerOpenBusEffect"):
            body = function_body(self.server, name)
            self.assertIn("SpliceKit_mixerManagedBusEntryForRoleDisplayIndex(role, effectIndex", body)

    def test_bus_remove_indexes_the_full_stack_by_effect_identity(self):
        resolve = function_body(self.server, "SpliceKit_mixerResolveEffectHandleParams")
        self.assertNotIn('params[@"effectIndex"]', resolve)
        mutation = function_body(self.server, "SpliceKit_mixerMutateBusEffects")
        self.assertIn("[allEffects indexOfObjectIdenticalTo:effect]", mutation)
        self.assertIn("@selector(operationRemoveEffectAtIndex:error:)", mutation)
        self.assertNotIn("@selector(removeEffectAtIndex:)", mutation)

    def test_poll_exception_clears_reentrancy_guard(self):
        body = function_body(self.panel, "pollTimerFired:")
        catch_start = body.index("@catch")
        catch_body = body[catch_start:]
        self.assertIn("self.isPolling = NO;", catch_body)


if __name__ == "__main__":
    unittest.main()

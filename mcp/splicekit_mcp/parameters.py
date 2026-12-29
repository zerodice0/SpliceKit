"""Final Cut Pro commands, effect parameters, and interface controls."""

from typing import Any, Literal

from .core import _err, _fmt, _tool_annotations, bridge, server


def _call(method: str, **params) -> str:
    result = bridge.call(method, **{key: value for key, value in params.items() if value is not None})
    if _err(result):
        return f"Error: {result.get('error', result)}"
    return _fmt(result)


@server.tool(annotations=_tool_annotations("list_commands"))
def list_commands(query: str | None = None, group: str | None = None) -> str:
    """List commands from Final Cut Pro's Command Editor, including their enabled state.

    Args:
        query: Search by command name, ID, description, or selector.
        group: Restrict results to a command group.
    """
    return _call("commands.list", query=query, group=group)


@server.tool(annotations=_tool_annotations("run_command"))
def run_command(command: str, repeat: int = 1) -> str:
    """Run an enabled Final Cut Pro command in the current editor context.

    Args:
        command: Command ID or exact name from list_commands.
        repeat: Number of times to run the command.
    """
    return _call("commands.run", command=command, repeat=repeat)


@server.tool(annotations=_tool_annotations("list_timeline_items"))
def list_timeline_items() -> str:
    """List every timeline item with its handle, including connected clips and connected storylines."""
    return _call("timeline.listItems")


@server.tool(annotations=_tool_annotations("select_timeline_items"))
def select_timeline_items(items: list[str]) -> str:
    """Select timeline items by handle, including clips under other clips.

    Args:
        items: Handles from list_timeline_items. An empty list deselects everything.
    """
    return _call("timeline.selectItems", items=items)


@server.tool(annotations=_tool_annotations("inspect_effects"))
def inspect_effects(item: str | None = None) -> str:
    """List live effects, transitions, and clip settings with their handles.

    Args:
        item: Timeline clip handle. Omit to inspect the selected clip.
    """
    return _call("effects.inspect", item=item)


@server.tool(annotations=_tool_annotations("get_plugin_schema"))
def get_plugin_schema(effect_id: str, hidden: bool = False) -> str:
    """Discover an installed plugin's parameter paths, types, and defaults without editing.

    Args:
        effect_id: Installed plugin ID from list_effects or list_transitions.
        hidden: Include hidden parameters.
    """
    return _call("effects.schema", effectID=effect_id, hidden=hidden)


@server.tool(annotations=_tool_annotations("change_effect"))
def change_effect(
    effect: str,
    action: Literal["enable", "disable", "remove", "move", "addMask", "removeMask", "addBuiltIn"],
    index: int | None = None,
    mask: Literal["shape", "color", "magnetic"] | None = None,
    effect_id: str | None = None,
) -> str:
    """Enable, disable, remove, reorder, or mask an applied effect.

    Args:
        effect: Live effect handle from inspect_effects.
        action: Change to make to the effect.
        index: Destination index for move, or the position of the mask for removeMask.
        mask: Mask type for addMask.
        effect_id: For addBuiltIn on a settings handle: an ID or name from its "available" list.
    """
    return _call("effects.change", effect=effect, action=action, index=index, mask=mask, effectID=effect_id)


@server.tool(annotations=_tool_annotations("effect_presets"))
def effect_presets(effect: str, preset: str | None = None) -> str:
    """List or apply presets for an Audio Unit effect.

    Args:
        effect: Live Audio Unit effect handle from inspect_effects.
        preset: Preset label to apply. Omit to list presets.
    """
    return _call("effects.presets", effect=effect, preset=preset)


@server.tool(annotations=_tool_annotations("get_parameters"))
def get_parameters(
    effect: str, parameter: str | None = None, time: float | None = None, hidden: bool = False,
) -> str:
    """Read one or all parameter values from an applied effect or clip setting.

    Args:
        effect: Live effect or settings handle from inspect_effects.
        parameter: Parameter path or unique label. Omit to read all parameters.
        time: Optional timeline time in seconds at which to sample the values.
        hidden: Include hidden parameters.
    """
    return _call("params.get", effect=effect, parameter=parameter, time=time, hidden=hidden)


@server.tool(annotations=_tool_annotations("set_parameters"))
def set_parameters(effect: str, values: list[dict]) -> str:
    """Set multiple values on an effect in a single undo step; an error cancels all writes.

    Args:
        effect: Live effect or settings handle from inspect_effects.
        values: Entries with parameter (path or unique label), value (typed JSON),
            and optional time (timeline seconds) to write a keyframe. Media wells and drop zones
            take a clip handle or a media file path; fonts take a font name.
    """
    return _call("params.set", effect=effect, values=values)


@server.tool(annotations=_tool_annotations("parameter_keyframes"))
def parameter_keyframes(
    effect: str,
    parameter: str,
    action: Literal["list", "add", "remove", "move", "clear", "interpolate"] = "list",
    time: float | None = None,
    to: float | None = None,
    interpolation: Literal["constant", "linear", "smooth"] | int | None = None,
) -> str:
    """List or edit keyframes on one effect parameter.

    Args:
        effect: Live effect or settings handle from inspect_effects.
        parameter: Parameter path or unique label.
        action: Keyframe operation; defaults to list.
        time: Timeline time in seconds of the keyframe to add or edit.
        to: New timeline time in seconds when moving a keyframe.
        interpolation: Interpolation mode for the interpolate action.
    """
    return _call("params.keyframes", effect=effect, parameter=parameter, action=action,
                 time=time, to=to, interpolation=interpolation)


@server.tool(annotations=_tool_annotations("reset_parameters"))
def reset_parameters(effect: str, parameter: str | None = None) -> str:
    """Restore effect parameters to their defaults.

    Args:
        effect: Live effect or settings handle from inspect_effects.
        parameter: Parameter path or unique label. Omit to reset the whole effect.
    """
    return _call("params.reset", effect=effect, parameter=parameter)


@server.tool(annotations=_tool_annotations("press_parameter"))
def press_parameter(effect: str, parameter: str) -> str:
    """Press a button exposed as an effect parameter.

    Args:
        effect: Live effect or settings handle from inspect_effects.
        parameter: Button path or unique label.
    """
    return _call("params.press", effect=effect, parameter=parameter)


@server.tool(annotations=_tool_annotations("list_interface_controls"))
def list_interface_controls(
    query: str | None = None, window: str | None = None, limit: int = 200,
) -> str:
    """List interface controls and their handles, values, and available options.

    Args:
        query: Search by control label, class, or identifier.
        window: Restrict to a window by title, class, or number.
        limit: Maximum number of controls to return.
    """
    return _call("ui.list", query=query, window=window, limit=limit)


@server.tool(annotations=_tool_annotations("use_interface_control"))
def use_interface_control(control: str, value: Any = None) -> str:
    """Press a control or set its value.

    Args:
        control: Live control handle from list_interface_controls.
        value: Option label, number, or text. Omit to press the control.
    """
    return _call("ui.act", control=control, value=value)

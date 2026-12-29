# Command-Line Guide

`Scripts/splicekit` controls a running Final Cut Pro with SpliceKit. It reaches every command in the
Command Editor, the parameters of every installed plugin, and the controls in open windows. The same
functions exist as RPC methods and MCP tools.

`Scripts/splicekit <verb> --help` lists the options of a verb. Add `--json` for the full result.

## Commands and menus

```sh
splicekit commands blade --available     # search the commands that work right now
splicekit run Blade                      # run one by ID or name
splicekit menu Modify --depth 2
splicekit menu-run Modify "Balance Color"
```

## Clips

`items` lists every timeline item, including connected clips, connected storylines, and clips that lie
under others. Most verbs work on the selected clip.

```sh
splicekit items
splicekit select obj_12
```

## Plugins

```sh
splicekit plugins vignette --type filter    # filter, audio, transition, generator, or title
splicekit schema "Channel EQ"               # its parameters, ranges, options, and defaults
splicekit apply "Channel EQ"                # by name, or by effectID when a name is not unique
splicekit effects                           # what is on the selected clip
splicekit effect-change "Gaussian" add-mask --mask shape       # shape, color, or magnetic
splicekit effect-change "Effect with Masks" remove-mask --index 0
splicekit effect-change Video add-built-in --id Transform
splicekit presets "Channel EQ" "01 Drums /Punchy Kick 02"
```

`effects` returns a row for each effect. `settings` rows hold values that belong to the clip, such as
volume. `built-in` rows are Transform, Crop, and so on. A mask puts its effect inside
"Effect with Masks", which holds the parameters of the masks.

## Parameters

```sh
splicekit get Vignette
splicekit set Vignette Size=0.4 Falloff=0.9          # one undo step; an error cancels all of it
splicekit set Vignette Size=0.9 --time 7             # writes a keyframe at 7 seconds
splicekit keyframes Vignette Size                    # list; also add, remove, move, clear, interpolate
splicekit keyframes Vignette Size interpolate --time 7 --interpolation smooth
splicekit reset Vignette Size
splicekit press "Shape Mask" "Control Points"
```

Name a parameter by its path, or by its label when that is unique. Values use the units shown in Final
Cut Pro: degrees for angles and dB for audio levels.

|Kind|Value|
|---|---|
|`number`, `integer`, `bool`, `text`|The value itself|
|`enum`|The option's label or number|
|`color`|`[r, g, b]` from 0 to 1, or `"#RRGGBB"`|
|`compound`|An object with the components to change, such as `{"X": 100}`|
|`font`|A PostScript or family name|
|`media`|A clip handle, the path of a media file, or `null`. A file is also imported into the event. A clip with a Magnetic Mask is refused, because Final Cut Pro quits when it shows one in a media well.|
|`data`|Data stored by a plugin. If it holds one string or number, set that value. If it holds several, use `{"content": {…}}` with the names that `get` shows.|
|`button`|No value. Use `press`.|
|`other`|A link to another object inside the Motion template. It cannot be changed.|

Without `--time`, `get` shows the first keyframe of an animated parameter.

`--hidden` also shows the parameters inside a Motion template, which the inspector does not show.
A parameter marked `locked` has no effect with the current settings.

## Interface controls

For plugin windows and panels that have no parameters:

```sh
splicekit ui "Export" --window "My Plugin"
splicekit ui-act obj_40            # press it
splicekit ui-act obj_41 "ProRes"   # choose an option, or set a value
```

Only standard macOS controls appear here. Areas that a plugin draws itself do not.

## Everything else

```sh
splicekit call playback.seekToTime '{"seconds": 2.5}'      # any RPC method
splicekit audit --output audit.jsonl                       # read every installed plugin's parameters
```

If a plugin crashes Final Cut Pro during an audit, restart it and add `--resume`.

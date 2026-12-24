"""Lua scripting and plugin tools."""

import json

from .core import (
    LOCAL_WRITE,
    READ_ONLY,
    _call_or_error,
    _err,
    _fmt,
    _tool_annotations,
    bridge,
    server,
)


# ── Lua Scripting ────────────────────────────────────────────────────────────


@server.tool(annotations=_tool_annotations("lua_execute"))
def lua_execute(code: str) -> str:
    """Execute Lua code in SpliceKit's embedded Lua 5.4 VM running inside FCP.

    The VM is persistent — variables and state survive between calls.
    Use the `sk` module for FCP operations:
      sk.blade(), sk.clips(), sk.seek(5.0), sk.rpc("method", {params}), etc.

    Returns output (from print()), result (last expression value), and any error.

    Examples:
      lua_execute("sk.blade()")
      lua_execute("local clips = sk.clips(); return #clips")
      lua_execute("for i=1,5 do sk.next_frame() end")
      lua_execute("x = 42")  -- persists: lua_execute("return x") → 42
    """
    r = bridge.call("lua.execute", code=code)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    parts = []
    if r.get("output"):
        parts.append(r["output"].rstrip())
    if r.get("result"):
        parts.append(f"→ {r['result']}")
    if r.get("error"):
        parts.append(f"Error: {r['error']}")
    return "\n".join(parts) if parts else "ok"


@server.tool(annotations=_tool_annotations("lua_execute_file"))
def lua_execute_file(path: str) -> str:
    """Execute a Lua script file in SpliceKit's VM.

    Path can be absolute or relative to ~/Library/Application Support/SpliceKit/lua/.

    Examples:
      lua_execute_file("examples/blade_every_n_seconds.lua")
      lua_execute_file("/tmp/my_script.lua")
    """
    r = bridge.call("lua.executeFile", path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    parts = []
    if r.get("output"):
        parts.append(r["output"].rstrip())
    if r.get("result"):
        parts.append(f"→ {r['result']}")
    if r.get("error"):
        parts.append(f"Error: {r['error']}")
    return "\n".join(parts) if parts else "ok"


@server.tool(annotations=_tool_annotations("lua_reset"))
def lua_reset() -> str:
    """Reset the Lua VM. All state (variables, loaded modules) is cleared and the sk module is re-registered."""
    r = bridge.call("lua.reset")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return "Lua VM reset"


@server.tool(annotations=_tool_annotations("lua_watch"))
def lua_watch(action: str = "list", path: str = "") -> str:
    """Manage Lua file watching for live coding.

    Actions:
      list   — show watched directories
      add    — watch a directory (files in auto/ subdirs execute on save)
      remove — stop watching a directory

    The default watched directory is ~/Library/Application Support/SpliceKit/lua/.
    Save .lua files to the auto/ subdirectory and they execute automatically on every save.
    """
    r = bridge.call("lua.watch", action=action, path=path)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


@server.tool(annotations=_tool_annotations("lua_state"))
def lua_state() -> str:
    """Get Lua VM state: memory usage, user-defined globals, watched paths, scripts directory."""
    r = bridge.call("lua.getState")
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ============================================================
# Plugin System
# ============================================================
# Plugins can register JSON-RPC methods that become available as
# MCP tools automatically. The plugin.listMethods endpoint returns
# all registered plugin methods with metadata.


@server.tool(annotations=_tool_annotations("plugin_list"))
def plugin_list() -> str:
    """List all loaded SpliceKit plugins with their manifests."""
    return _call_or_error("plugin.list")


@server.tool(annotations=_tool_annotations("plugin_list_methods"))
def plugin_list_methods() -> str:
    """List all registered plugin methods with descriptions and parameter schemas."""
    return _call_or_error("plugin.listMethods")


def _register_plugin_tools():
    """Query SpliceKit for registered plugin methods and create MCP tools dynamically.

    Called at module load time. If FCP isn't running yet, this silently skips —
    plugin methods can still be called through the raw_call tool. Use
    reload_plugin_tools() to refresh after FCP launches or plugins change.
    """
    try:
        r = bridge.call("plugin.listMethods")
        if _err(r) or "methods" not in r:
            return 0
        count = 0
        for m in r["methods"]:
            method_name = m.get("name")
            if not method_name:
                continue

            # Build a safe tool name: com.example.plugin.greet -> com_example_plugin_greet
            tool_name = "plugin_" + method_name.replace(".", "_")
            description = m.get("description", f"Plugin method: {method_name}")
            plugin_name = m.get("pluginId", "")
            short_name = m.get("shortName", method_name)
            read_only = m.get("readOnly", False)

            # Create a closure that captures the method name
            def make_handler(mn):
                def handler(params: str = "{}") -> str:
                    try:
                        p = json.loads(params)
                    except json.JSONDecodeError as e:
                        return f"Invalid JSON params: {e}"
                    r = bridge.call(mn, **p)
                    if _err(r):
                        return f"Error: {r.get('error', r)}"
                    return _fmt(r)
                handler.__name__ = tool_name
                handler.__doc__ = description
                return handler

            annotations = dict(READ_ONLY if read_only else LOCAL_WRITE)
            title = f"{plugin_name}: {short_name}" if plugin_name else short_name
            annotations["title"] = title
            server.tool(annotations=annotations)(make_handler(method_name))
            count += 1
        return count
    except Exception:
        return 0  # FCP not running yet — no plugin tools to register


# Register plugin tools at startup (best-effort)
_plugin_tool_count = _register_plugin_tools()


@server.tool(annotations=_tool_annotations("reload_plugin_tools"))
def reload_plugin_tools() -> str:
    """Reload plugin tools from SpliceKit.

    Call this after FCP launches or after installing new plugins to make their
    methods available as MCP tools. Note: tools registered in a previous call
    remain available — this adds any newly registered plugin methods.
    """
    count = _register_plugin_tools()
    return json.dumps({"registered": count, "status": "ok"})

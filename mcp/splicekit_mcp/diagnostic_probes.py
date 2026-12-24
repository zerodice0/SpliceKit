"""Runtime breakpoints, tracing, and other diagnostic probes."""

from .core import _err, _fmt, _tool_annotations, bridge, server


# ---------------------------------------------------------------------------
# Debug: Breakpoints
# ---------------------------------------------------------------------------
# True breakpoints that freeze FCP mid-execution. The JSON-RPC server
# stays alive on a background thread so you can inspect state while paused.

@server.tool(annotations=_tool_annotations("debug_breakpoint"))
def debug_breakpoint(action: str = "list", class_name: str = "", selector: str = "",
                     condition: str = "", hit_count: int = 0, one_shot: bool = False,
                     key_path: str = "", store_result: bool = False,
                     class_method: bool = False) -> str:
    """Set, manage, and interact with in-process breakpoints on FCP methods.

    True breakpoints that pause FCP execution, let you inspect state, then continue.
    FCP's UI freezes while paused (same as Xcode). The JSON-RPC server stays alive
    on a separate thread so you can inspect and continue.

    Args:
        action: One of:
            - "add": Set a breakpoint on className.selector
            - "remove": Remove a breakpoint
            - "removeAll": Remove all breakpoints (auto-resumes if paused)
            - "list": List all breakpoints and paused state
            - "enable": Re-enable a disabled breakpoint
            - "disable": Disable without removing
            - "continue": Resume paused execution
            - "step": Resume but auto-break on next call to same class
            - "inspect": Get current paused state (self, args, call stack)
            - "inspectSelf": Evaluate a keyPath on the paused self object
        class_name: ObjC class name (e.g. "FFAnchoredTimelineModule")
        selector: ObjC selector (e.g. "blade:")
        condition: Optional keyPath on self that must be truthy for bp to fire
        hit_count: Only fire after this many calls (skip earlier ones)
        one_shot: If true, auto-remove after first hit
        key_path: For inspectSelf — the property path to evaluate
        store_result: For inspectSelf — store the result as a handle
        class_method: If true, breakpoint a class method (+) instead of instance (-)

    When a breakpoint fires, a "breakpoint.hit" event is broadcast with:
    - selfClass, self description, selfHandle
    - firstArg (if present), firstArgHandle
    - callStack (up to 20 frames)
    - threadName, isMainThread

    While paused, use debug_eval(), call_method_with_args(), or inspectSelf
    to examine state before continuing.
    """
    params = {"action": action}
    if class_name:
        params["className"] = class_name
    if selector:
        params["selector"] = selector
    if condition:
        params["condition"] = condition
    if hit_count > 0:
        params["hitCount"] = hit_count
    if one_shot:
        params["oneShot"] = True
    if key_path:
        params["keyPath"] = key_path
    if store_result:
        params["storeResult"] = True
    if class_method:
        params["classMethod"] = True
    r = bridge.call("debug.breakpoint", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Method Tracing
# ---------------------------------------------------------------------------
# Non-blocking alternative to breakpoints. Swizzles methods to log calls
# without pausing. Good for understanding call patterns and frequencies.

@server.tool(annotations=_tool_annotations("debug_trace_method"))
def debug_trace_method(action: str = "list", class_name: str = "", selector: str = "",
                       log_stack: bool = False, log_args: bool = True,
                       limit: int = 50, class_method: bool = False) -> str:
    """Trace ObjC method calls without pausing execution.

    Swizzles the target method to log every call with timestamp, self, and
    optionally the call stack. Traces are stored in a circular buffer (500 entries)
    and broadcast to MCP clients in real-time.

    Use this when you want to observe call patterns without freezing FCP.
    Use debug_breakpoint() when you need to pause and inspect.

    Args:
        action: One of:
            - "add": Start tracing className.selector
            - "remove": Stop tracing a specific method
            - "removeAll": Stop all traces
            - "list": List active traces
            - "getLog": Read trace log entries
            - "clearLog": Clear the trace log buffer
        class_name: ObjC class name
        selector: ObjC selector
        log_stack: Include call stack in trace entries (slower but more info)
        log_args: Log argument info (default true)
        limit: For getLog — max entries to return
        class_method: Trace a class method (+) instead of instance (-)
    """
    params = {"action": action}
    if class_name:
        params["className"] = class_name
    if selector:
        params["selector"] = selector
    if log_stack:
        params["logStack"] = True
    if not log_args:
        params["logArgs"] = False
    if action == "getLog":
        params["limit"] = limit
    if class_method:
        params["classMethod"] = True
    r = bridge.call("debug.traceMethod", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Property Watching (KVO)
# ---------------------------------------------------------------------------
# Uses ObjC Key-Value Observing to fire events whenever a property changes.
# Replaces hardware watchpoints -- works on any KVO-compliant property.

@server.tool(annotations=_tool_annotations("debug_watch"))
def debug_watch(action: str = "list", handle: str = "", class_name: str = "",
                key_path: str = "", watch_key: str = "") -> str:
    """Watch ObjC property changes via KVO (Key-Value Observing).

    When a watched property changes, old/new values are broadcast to MCP clients.

    Args:
        action: One of:
            - "add": Start watching a property
            - "remove": Stop watching (requires watch_key)
            - "removeAll": Stop all watches
            - "list": List active watches
        handle: Object handle (e.g. "obj_1") to watch
        class_name: Class name (resolved to singleton if no handle)
        key_path: The property to watch (e.g. "mainWindow", "sequence.displayName")
        watch_key: For remove — the key returned when the watch was created
    """
    params = {"action": action}
    if handle:
        params["handle"] = handle
    if class_name:
        params["className"] = class_name
    if key_path:
        params["keyPath"] = key_path
    if watch_key:
        params["watchKey"] = watch_key
    r = bridge.call("debug.watch", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Crash Handler
# ---------------------------------------------------------------------------
# Catches NSExceptions and Unix signals before the process dies,
# so you get a stack trace instead of a silent crash.

@server.tool(annotations=_tool_annotations("debug_crash_handler"))
def debug_crash_handler(action: str = "install") -> str:
    """Install or query the in-process crash handler.

    Catches uncaught NSExceptions and Unix signals (SIGABRT, SIGSEGV, SIGBUS,
    SIGFPE, SIGILL) inside FCP. Captures full stack traces and broadcasts to
    MCP clients before the process terminates.

    Args:
        action: One of:
            - "install": Install exception + signal handlers (idempotent)
            - "status": Check if installed + crash count
            - "getLog": Read captured crash stack traces
            - "clearLog": Clear the crash log
    """
    r = bridge.call("debug.crashHandler", action=action)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Thread Inspection
# ---------------------------------------------------------------------------
# Lists all ~45 threads in FCP's process with CPU usage via Mach APIs.

@server.tool(annotations=_tool_annotations("debug_threads"))
def debug_threads(detailed: bool = False) -> str:
    """List all threads in FCP's process with CPU usage and state.

    Uses Mach kernel APIs for accurate thread counts and per-thread metrics.

    Args:
        detailed: If true, include per-thread CPU usage, run state, and
                  call stacks for the current and main threads.

    Returns thread count, operation queue info, and optionally per-thread:
    - cpuUsage (percentage 0-100)
    - userTime / systemTime (seconds)
    - runState (1=running, 2=stopped, 3=waiting)
    - suspended flag
    """
    r = bridge.call("debug.threads", detailed=detailed)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Expression Evaluation
# ---------------------------------------------------------------------------
# Like lldb's `po` command. Walks ObjC property chains at runtime.

@server.tool(annotations=_tool_annotations("debug_eval"))
def debug_eval(expression: str = "", chain: str = "", target: str = "",
               store_result: bool = False) -> str:
    """Evaluate ObjC property chains inside FCP's process.

    Two modes:
    1. Dot expression: "NSApp.delegate._targetLibrary.displayName"
    2. Chain array: ["delegate", "_targetLibrary", "displayName"]

    Each step tries respondsToSelector: first, then KVC valueForKey: as fallback.

    Args:
        expression: Dot-separated property chain (e.g. "NSApp.delegate.className")
                   Starting points: "NSApp", "obj_XXX" (handle), or any class name
        chain: Comma-separated chain of property/method names (alternative to expression)
               e.g. "delegate,_targetLibrary,displayName"
        target: Object handle to start the chain from (e.g. "obj_1"). If omitted,
                starts from NSApp for chain mode.
        store_result: Store the final result as a handle for further inspection

    Returns the result value, its class, and optionally a handle.
    """
    params = {}
    if expression:
        params["expression"] = expression
    if chain:
        params["chain"] = [s.strip() for s in chain.split(",")]
    if target:
        params["target"] = target
    if store_result:
        params["storeResult"] = True
    r = bridge.call("debug.eval", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Hot Plugin Loading
# ---------------------------------------------------------------------------
# dlopen for live-patching FCP without restarting.

@server.tool(annotations=_tool_annotations("debug_load_plugin"))
def debug_load_plugin(action: str = "list", path: str = "") -> str:
    """Load code into FCP's running process, or stop its RPC methods.

    Load compiled .dylib or .bundle files without restarting FCP.
    The dylib's __attribute__((constructor)) runs immediately on load.
    Use for hot-patching fixes or adding features at runtime.

    Args:
        action: One of:
            - "load": Load a dylib or bundle into FCP
            - "unload": Stop the RPC methods of a loaded dylib. Its code stays
              loaded until FCP restarts, so load a rebuilt dylib after a restart
            - "list": List currently loaded plugins
        path: File path to the .dylib or .bundle to load/unload

    Workflow:
    1. Write patch code (ObjC with constructor function)
    2. Compile: clang -dynamiclib -framework Foundation -o /tmp/fix.dylib fix.m
    3. Load: debug_load_plugin(action="load", path="/tmp/fix.dylib")
    4. Test the change
    5. Restart FCP to remove the patch
    """
    params = {"action": action}
    if path:
        params["path"] = path
    r = bridge.call("debug.loadPlugin", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)


# ---------------------------------------------------------------------------
# Debug: Notification Observation
# ---------------------------------------------------------------------------
# Subscribe to NSNotificationCenter events. FCP posts 337+ named
# notifications internally -- this lets you see them in real time.

@server.tool(annotations=_tool_annotations("debug_observe_notification"))
def debug_observe_notification(action: str = "list", name: str = "",
                               log_object: bool = False) -> str:
    """Subscribe to FCP's internal NSNotification events.

    Events are broadcast to MCP clients in real-time with notification name,
    object class, and userInfo dictionary.

    Args:
        action: One of:
            - "add": Start observing a notification
            - "remove": Stop observing (requires name)
            - "removeAll": Stop all observers
            - "list": List active observers
        name: Notification name (e.g. "FFEffectsChangedNotification").
              Use "*" to observe ALL notifications (high volume — use briefly).
        log_object: Include the notification's object description in events

    Common notifications:
    - FFEffectsChangedNotification: effect stack modified
    - FFEffectStackChangedNotification: effect added/removed
    - FFAssetMediaChangedNotification: media asset changes
    - FFBeatGridSettingsChangedNotification: beat grid toggled
    - FFQTMovieExporterFinishedNotification: export completes
    See fcp_symbols/notifications.txt for all 337 notification names.
    """
    params = {"action": action}
    if name:
        params["name"] = name
    if log_object:
        params["logObject"] = True
    r = bridge.call("debug.observeNotification", **params)
    if _err(r):
        return f"Error: {r.get('error', r)}"
    return _fmt(r)

#!/usr/bin/env python3
"""
SpliceKit MCP Server — the bridge between AI tools and Final Cut Pro.

This is the MCP (Model Context Protocol) server that Claude and other AI tools
talk to. It exposes FCP's entire editing API as MCP tools. Under the hood, each
tool just sends a JSON-RPC request to the SpliceKit dylib running inside FCP's
process (127.0.0.1:9876) and returns the result.

The tools are intentionally verbose in their docstrings because that's what the
AI model sees when deciding which tool to use and how to call it.
"""

import sys

# Import tool domains in registration order without writing into the signed app.
_previous_dont_write_bytecode = sys.dont_write_bytecode
sys.dont_write_bytecode = True
try:
    from splicekit_mcp import (
        core,
        timeline,
        timeline_objects,
        fcpxml,
        timeline_edits,
        timeline_cuts,
        inspection_and_transcripts,
        editor,
        editor_controls,
        parameters,
        mixer,
        projects,
        otio,
        application,
        music,
        music_timeline,
        diagnostics,
        diagnostic_probes,
        media_editing,
        captions,
        automation,
        automation_context,
        finishing,
    )
finally:
    sys.dont_write_bytecode = _previous_dont_write_bytecode


# MCP servers communicate over stdio -- the AI tool framework handles the transport
if __name__ == "__main__":
    core.server.run(transport="stdio")

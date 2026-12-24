"""
ida_import_runtime.py — IDAPython script to enrich IDA decompilation with live ObjC runtime data.

Load this script inside IDA Pro (File > Script file, or Alt+F7) after exporting
runtime metadata with fcp_runtime_export.py.

Import pipeline:
    Phase 1: Create struct types from class ivars with typed members
    Phase 2: Register types in local type library (til)
    Phase 3: Rename functions to ObjC names and set prototypes
    Phase 4: Resolve objc_msgSend cross-references
    Phase 5: Add class hierarchy and protocol comments
    Phase 6: Create enums for known constants
    Phase 7: Organize functions into class folders
    Phase 8: Trigger type propagation

Usage in IDA:
    1. Export metadata:  python3 fcp_runtime_export.py --binary Flexo -o ida_export
    2. Open the matching binary in IDA Pro
    3. Run this script: File > Script file > ida_import_runtime.py
    4. Select the JSON file when prompted (e.g., ida_export/Flexo.json)

Requires: IDA Pro 7.0+ with IDAPython (Python 3)
"""

import json
import os
import sys

# Add the tools directory to path so IDA can import the runtime importer.
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from ida_objc_types import ObjCTypeParser, build_class_struct, KNOWN_STRUCTS

from ida_runtime_import.ida_api import IDA_AVAILABLE
from ida_runtime_import.importer import IDAImporter

if IDA_AVAILABLE:
    from ida_runtime_import.ida_api import idaapi


def generate_header(json_path: str, output_path: str):
    """Generate a C header file from runtime metadata (for use outside IDA too)."""
    with open(json_path) as f:
        data = json.load(f)

    classes = data.get("classes", [])
    binary_name = data.get("binary", "unknown")
    parser = ObjCTypeParser()

    lines = [
        f"/* Auto-generated from SpliceKit runtime export: {binary_name} */",
        f"/* {len(classes)} classes */",
        "",
        "#pragma once",
        "#include <objc/objc.h>",
        "#include <CoreMedia/CoreMedia.h>",
        "#include <CoreGraphics/CoreGraphics.h>",
        "",
    ]

    # Forward declarations
    for cls in classes:
        if isinstance(cls, str):
            lines.append(f"@class {cls};")
        else:
            lines.append(f"@class {cls['name']};")
    lines.append("")

    # Struct definitions
    for cls in classes:
        if isinstance(cls, str):
            continue
        struct_def = build_class_struct(cls, parser)
        if struct_def:
            lines.append(struct_def)
            lines.append("")

    # Discovered struct definitions from type parsing
    for name, definition in parser.get_struct_definitions().items():
        if name not in KNOWN_STRUCTS:
            lines.append(definition)
            lines.append("")

    with open(output_path, "w") as f:
        f.write("\n".join(lines))
    print(f"Generated header: {output_path}")


# ---- Entry point ----

def main():
    """Entry point when run inside IDA or from command line."""
    if IDA_AVAILABLE:
        json_path = idaapi.ask_file(0, "*.json", "Select runtime export JSON")
        if not json_path:
            print("Cancelled.")
            return

        importer = IDAImporter(json_path)
        importer.import_all(dry_run=False)
        print("\nDone! Refresh the decompiler view (F5) to see improved pseudocode.")
    else:
        import argparse
        ap = argparse.ArgumentParser(description="IDA Pro runtime metadata importer (dry-run outside IDA)")
        ap.add_argument("json_file", help="Path to per-binary JSON export")
        ap.add_argument("--dry-run", action="store_true", default=True,
                        help="Print what would be done (default outside IDA)")
        ap.add_argument("--header", help="Generate C header file instead of IDA import")
        ap.add_argument("--max-classes", type=int, default=0,
                        help="Limit number of classes to process (0=all)")
        args = ap.parse_args()

        if args.header:
            generate_header(args.json_file, args.header)
            return

        importer = IDAImporter(args.json_file)
        if args.max_classes > 0:
            importer.classes = importer.classes[:args.max_classes]
        importer.import_all(dry_run=True)


if __name__ == "__main__":
    main()

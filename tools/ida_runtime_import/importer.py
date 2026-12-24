"""Apply runtime types, methods, and class metadata to an IDA database."""

import json
import os

from ida_objc_types import ObjCTypeParser, build_class_struct, KNOWN_STRUCTS

from .function_metadata import FunctionMetadata
from .ida_api import IDA_AVAILABLE

if IDA_AVAILABLE:
    from .ida_api import (
        HAS_DIRTREE, HAS_HEXRAYS, ida_auto, ida_bytes, ida_enum, ida_name,
        ida_struct, ida_typeinf, idaapi,
    )

    if HAS_DIRTREE:
        from .ida_api import ida_dirtree
    if HAS_HEXRAYS:
        from .ida_api import ida_hexrays


# Known struct sizes for ivar typing (arm64)
STRUCT_SIZES = {
    "CGPoint": 16, "CGSize": 16, "CGRect": 32,
    "CGAffineTransform": 48, "NSRange": 16, "_NSRange": 16,
    "CMTime": 24, "CMTimeRange": 48, "CMTimeMapping": 96,
}


def _size_for_parsed_type(parsed) -> int:
    """Determine byte size for a parsed type on arm64."""
    if parsed.c_type in ("BOOL", "char", "unsigned char"):
        return 1
    elif parsed.c_type in ("short", "unsigned short"):
        return 2
    elif parsed.c_type in ("int", "unsigned int", "int32_t", "uint32_t", "float"):
        return 4
    elif parsed.c_type in ("double", "long long", "unsigned long long"):
        return 8
    elif parsed.is_pointer or parsed.c_type in ("id", "Class", "SEL",
                                                  "id /* block */", "char *", "void *"):
        return 8
    elif parsed.is_struct:
        return STRUCT_SIZES.get(parsed.struct_name, 8)
    return 8


def _flag_for_size(size: int):
    """Return IDA data flag for a given byte size."""
    if size == 1:
        return ida_bytes.FF_BYTE
    elif size == 2:
        return ida_bytes.FF_WORD
    elif size == 4:
        return ida_bytes.FF_DWORD
    else:
        return ida_bytes.FF_QWORD


class IDAImporter(FunctionMetadata):
    """Imports runtime metadata into an IDA database."""

    def __init__(self, json_path: str, image_map_path: str = None):
        with open(json_path) as f:
            self.data = json.load(f)

        self.classes = self.data.get("classes", [])
        self.image_info = self.data.get("image", {})
        self.binary_name = self.data.get("binary", "")

        # Load image map for ASLR slide
        if image_map_path is None:
            image_map_path = os.path.join(os.path.dirname(json_path), "_image_map.json")

        self.slide = 0
        self.runtime_base = 0
        if os.path.exists(image_map_path):
            with open(image_map_path) as f:
                image_map = json.load(f)
            if self.binary_name in image_map:
                info = image_map[self.binary_name]
                self.slide = int(info.get("slide", "0x0"), 16)
                self.runtime_base = int(info.get("baseAddress", "0x0"), 16)
        elif self.image_info:
            self.slide = int(self.image_info.get("slide", "0x0"), 16)
            self.runtime_base = int(self.image_info.get("baseAddress", "0x0"), 16)

        self.parser = ObjCTypeParser()

        # Build selector -> [(class_name, ida_addr, is_class_method, type_enc)] lookup
        self.selector_map: dict[str, list] = {}

        # Stats
        self.stats = {
            "functions_renamed": 0,
            "prototypes_set": 0,
            "structs_created": 0,
            "member_types_set": 0,
            "til_types_added": 0,
            "comments_added": 0,
            "xrefs_added": 0,
            "folders_created": 0,
            "errors": 0,
        }

    def runtime_to_ida(self, runtime_addr: int) -> int:
        """Convert a runtime IMP address to an IDA database address."""
        if self.slide == 0:
            return runtime_addr
        return runtime_addr - self.slide

    def import_all(self, dry_run: bool = False):
        """Run the full import pipeline."""
        print(f"Importing {len(self.classes)} classes from {self.binary_name}")
        print(f"ASLR slide: 0x{self.slide:X}")
        print(f"Runtime base: 0x{self.runtime_base:X}")
        if IDA_AVAILABLE:
            ida_base = idaapi.get_imagebase()
            print(f"IDA image base: 0x{ida_base:X}")
        print()

        # Build the selector map first (needed for xref resolution)
        self._build_selector_map()

        print("=== Phase 1: Creating struct types from ivars ===")
        self._create_structs(dry_run)

        print("\n=== Phase 2: Registering types in local type library ===")
        self._register_til_types(dry_run)

        print("\n=== Phase 3: Renaming functions and setting prototypes ===")
        self._rename_and_type_functions(dry_run)

        print("\n=== Phase 4: Resolving objc_msgSend cross-references ===")
        self._resolve_msgsend_xrefs(dry_run)

        print("\n=== Phase 5: Adding class hierarchy comments ===")
        self._add_class_comments(dry_run)

        print("\n=== Phase 6: Creating enums ===")
        self._create_enums(dry_run)

        print("\n=== Phase 7: Organizing functions into class folders ===")
        self._organize_function_folders(dry_run)

        print("\n=== Phase 8: Triggering type propagation ===")
        self._trigger_type_propagation(dry_run)

        print("\n=== Import Summary ===")
        for k, v in self.stats.items():
            print(f"  {k}: {v}")

    def _create_structs(self, dry_run: bool):
        """Create IDA struct types from class ivar metadata with typed members."""
        for cls in self.classes:
            if isinstance(cls, str):
                continue
            if not cls.get("ivars"):
                continue

            class_name = cls["name"]
            if dry_run:
                print(f"  Would create struct: {class_name} ({len(cls['ivars'])} fields)")
                continue

            if not IDA_AVAILABLE:
                continue

            # Delete existing struct
            sid = ida_struct.get_struc_id(class_name)
            if sid != idaapi.BADADDR:
                ida_struct.del_struc(ida_struct.get_struc(sid))

            sid = ida_struct.add_struc(idaapi.BADADDR, class_name, 0)
            if sid == idaapi.BADADDR:
                self.stats["errors"] += 1
                continue

            sptr = ida_struct.get_struc(sid)

            # Get ivar layout info for strong/weak annotation
            ivar_layout = cls.get("ivarLayout", {})
            strong_indices = set(ivar_layout.get("strong", []))
            weak_indices = set(ivar_layout.get("weak", []))

            for ivar in cls["ivars"]:
                offset = ivar.get("offset", -1)
                if offset < 0:
                    continue

                name = ivar["name"]
                type_enc = ivar.get("type", "?")
                parsed = self.parser.parse(type_enc)
                size = _size_for_parsed_type(parsed)
                flag = _flag_for_size(size)

                err = ida_struct.add_struc_member(sptr, name, offset, flag, None, size)
                if err != 0:
                    continue

                # Set typed member info (the key improvement for pseudocode)
                member = ida_struct.get_member_by_name(sptr, name)
                if member:
                    tinfo = ida_typeinf.tinfo_t()
                    c_decl = parsed.c_type
                    # Add strong/weak annotation as comment
                    ptr_index = offset // 8  # pointer-sized slots
                    if ptr_index in weak_indices:
                        c_decl = f"__weak {c_decl}"

                    if ida_typeinf.parse_decl(tinfo, None, f"{c_decl} x;", ida_typeinf.PT_SIL):
                        if ida_struct.set_member_tinfo(sptr, member, 0, tinfo,
                                                        ida_struct.SET_MEMTI_MAY_DESTROY):
                            self.stats["member_types_set"] += 1

            self.stats["structs_created"] += 1

    def _register_til_types(self, dry_run: bool):
        """Register struct definitions in IDA's local type library for persistence."""
        if dry_run:
            struct_count = sum(1 for cls in self.classes
                             if not isinstance(cls, str) and cls.get("ivars"))
            print(f"  Would register {struct_count} types in local til")
            return

        if not IDA_AVAILABLE:
            return

        til = ida_typeinf.get_idati()
        registered = 0

        for cls in self.classes:
            if isinstance(cls, str):
                continue
            if not cls.get("ivars"):
                continue

            class_name = cls["name"]
            struct_def = build_class_struct(cls, self.parser)
            if not struct_def:
                continue

            tinfo = ida_typeinf.tinfo_t()
            if ida_typeinf.parse_decl(tinfo, til, struct_def + ";", ida_typeinf.PT_SIL):
                # Save to local types
                tinfo.set_named_type(til, class_name, ida_typeinf.NTF_REPLACE)
                registered += 1

        # Also register discovered structs from type encoding parsing
        for name, definition in self.parser.get_struct_definitions().items():
            if name in KNOWN_STRUCTS:
                continue
            tinfo = ida_typeinf.tinfo_t()
            if ida_typeinf.parse_decl(tinfo, til, definition + ";", ida_typeinf.PT_SIL):
                tinfo.set_named_type(til, name, ida_typeinf.NTF_REPLACE)
                registered += 1

        self.stats["til_types_added"] = registered
        print(f"  Registered {registered} types in local til")

    def _create_enums(self, dry_run: bool):
        """Create enums for known FCP constant sets."""
        enums = {
            "ProAppSupportLogLevel": {
                "LOG_TRACE": 0,
                "LOG_DEBUG": 1,
                "LOG_INFO": 2,
                "LOG_WARNING": 3,
                "LOG_ERROR": 4,
                "LOG_FAILURE": 5,
            },
            "TLKDebugOption": {
                "TLK_ShowItemLaneIndex": 0,
                "TLK_ShowMisalignedEdges": 1,
                "TLK_ShowRenderBar": 2,
                "TLK_ShowHiddenGapItems": 3,
                "TLK_ShowHiddenItemHeaders": 4,
                "TLK_ShowInvalidLayoutRects": 5,
                "TLK_ShowContainerBounds": 6,
                "TLK_ShowContentLayers": 7,
                "TLK_ShowRulerBounds": 8,
                "TLK_ShowUsedRegion": 9,
                "TLK_ShowZeroHeightSpineItems": 10,
                "TLK_PerformanceMonitorEnabled": 11,
            },
        }

        for name, members in enums.items():
            if dry_run:
                print(f"  Would create enum: {name} ({len(members)} members)")
                continue

            if not IDA_AVAILABLE:
                continue

            eid = ida_enum.get_enum(name)
            if eid != idaapi.BADADDR:
                continue

            eid = ida_enum.add_enum(idaapi.BADADDR, name, 0)
            if eid == idaapi.BADADDR:
                self.stats["errors"] += 1
                continue

            for member_name, value in members.items():
                ida_enum.add_enum_member(eid, member_name, value)

    def _organize_function_folders(self, dry_run: bool):
        """Organize renamed functions into class-based folders (IDA 7.7+)."""
        if not IDA_AVAILABLE or not HAS_DIRTREE:
            if dry_run:
                class_count = sum(1 for cls in self.classes
                                 if not isinstance(cls, str)
                                 and (cls.get("instanceMethods") or cls.get("classMethods")))
                print(f"  Would create {class_count} class folders")
            return

        if dry_run:
            return

        try:
            dt = ida_dirtree.get_std_dirtree(ida_dirtree.DIRTREE_FUNCS)
            if not dt:
                return

            # Create ObjC root folder
            dt.mkdir("ObjC")
            folders_created = 0

            for cls in self.classes:
                if isinstance(cls, str):
                    continue
                class_name = cls["name"]
                all_methods = cls.get("instanceMethods", []) + cls.get("classMethods", [])
                if not all_methods:
                    continue

                folder_path = f"ObjC/{class_name}"
                dt.mkdir(folder_path)

                for method in all_methods:
                    imp = int(method.get("imp", "0x0"), 16)
                    if imp == 0:
                        continue
                    ida_addr = self.runtime_to_ida(imp)
                    func_name = ida_name.get_name(ida_addr)
                    if func_name:
                        try:
                            dt.rename(func_name, f"{folder_path}/{func_name}")
                        except Exception:
                            pass

                folders_created += 1

            self.stats["folders_created"] = folders_created
            print(f"  Created {folders_created} class folders")
        except Exception as e:
            print(f"  Folder organization skipped: {e}")

    def _trigger_type_propagation(self, dry_run: bool):
        """Trigger IDA's type propagation after all types are set."""
        if dry_run:
            print("  Would trigger ida_auto.auto_wait() for type propagation")
            return

        if not IDA_AVAILABLE:
            return

        print("  Running type propagation (auto_wait)...")
        ida_auto.auto_wait()
        print("  Type propagation complete")

        # Optionally refresh hex-rays decompiler cache
        if HAS_HEXRAYS:
            try:
                ida_hexrays.init_hexrays_plugin()
                print("  Hex-Rays decompiler cache refreshed")
            except Exception:
                pass

    def dump_stats_json(self, path: str):
        """Write import stats to a JSON file."""
        with open(path, "w") as f:
            json.dump(self.stats, f, indent=2)

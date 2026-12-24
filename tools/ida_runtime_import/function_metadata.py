"""IDA naming, typing, and cross-references for ObjC methods."""

from .ida_api import IDA_AVAILABLE

if IDA_AVAILABLE:
    from .ida_api import ida_name, ida_typeinf, ida_xref, idaapi, idautils, idc


class FunctionMetadata:
    def _build_selector_map(self):
        """Build selector -> implementations lookup for xref resolution."""
        for cls in self.classes:
            if isinstance(cls, str):
                continue
            class_name = cls["name"]
            for method in cls.get("instanceMethods", []):
                sel = method.get("selector", "")
                imp = int(method.get("imp", "0x0"), 16)
                if sel and imp:
                    self.selector_map.setdefault(sel, []).append(
                        (class_name, self.runtime_to_ida(imp), False, method.get("typeEncoding", "")))
            for method in cls.get("classMethods", []):
                sel = method.get("selector", "")
                imp = int(method.get("imp", "0x0"), 16)
                if sel and imp:
                    self.selector_map.setdefault(sel, []).append(
                        (class_name, self.runtime_to_ida(imp), True, method.get("typeEncoding", "")))

        print(f"  Built selector map: {len(self.selector_map)} unique selectors, "
              f"{sum(len(v) for v in self.selector_map.values())} implementations")

    def _rename_and_type_functions(self, dry_run: bool):
        """Rename functions to ObjC names and set type signatures."""
        for cls in self.classes:
            if isinstance(cls, str):
                continue
            class_name = cls["name"]

            for method in cls.get("instanceMethods", []):
                self._process_method(class_name, method, False, dry_run)
            for method in cls.get("classMethods", []):
                self._process_method(class_name, method, True, dry_run)

    def _process_method(self, class_name: str, method: dict,
                        is_class_method: bool, dry_run: bool):
        """Process a single method: rename function and set prototype."""
        selector = method.get("selector", "")
        imp_str = method.get("imp", "0x0")
        type_enc = method.get("typeEncoding", "")
        image = method.get("image", "")  # from dladdr — which binary owns the IMP

        runtime_addr = int(imp_str, 16)
        if runtime_addr == 0:
            return

        ida_addr = self.runtime_to_ida(runtime_addr)
        prefix = "+" if is_class_method else "-"
        objc_name = f"{prefix}[{class_name} {selector}]"

        if dry_run:
            suffix = f" (from {image})" if image else ""
            if type_enc:
                proto = self.parser.method_to_ida_prototype(
                    type_enc, class_name, selector, is_class_method)
                print(f"  0x{ida_addr:X}: {objc_name}  ->  {proto}{suffix}")
            else:
                print(f"  0x{ida_addr:X}: {objc_name}{suffix}")
            return

        if not IDA_AVAILABLE:
            return

        # Rename
        if ida_name.set_name(ida_addr, objc_name, ida_name.SN_NOWARN | ida_name.SN_FORCE):
            self.stats["functions_renamed"] += 1
        else:
            safe_name = (f"{'_OBJC_CLASS_' if is_class_method else '_OBJC_INST_'}"
                        f"{class_name}_{selector.replace(':', '_')}")
            if ida_name.set_name(ida_addr, safe_name, ida_name.SN_NOWARN):
                self.stats["functions_renamed"] += 1

        # Set prototype
        if type_enc:
            try:
                proto = self.parser.method_to_ida_prototype(
                    type_enc, class_name, selector, is_class_method)
                tinfo = ida_typeinf.tinfo_t()
                if ida_typeinf.parse_decl(tinfo, None, proto + ";", ida_typeinf.PT_SIL):
                    if ida_typeinf.apply_tinfo(ida_addr, tinfo, ida_typeinf.TINFO_DEFINITE):
                        self.stats["prototypes_set"] += 1
            except Exception:
                self.stats["errors"] += 1

        # Add category annotation if IMP lives in a different image
        if image and image != self.binary_name:
            existing_cmt = idc.get_func_cmt(ida_addr, 1) or ""
            cat_note = f"Category from: {image}"
            if cat_note not in existing_cmt:
                idc.set_func_cmt(ida_addr, f"{existing_cmt}\n{cat_note}".strip(), 1)

    def _resolve_msgsend_xrefs(self, dry_run: bool):
        """Resolve objc_msgSend call sites to actual implementations.

        For each call to objc_msgSend, read the selector argument and look up
        which class(es) implement it. Add cross-references and comments.
        """
        if not IDA_AVAILABLE and not dry_run:
            return

        if dry_run:
            print(f"  Would scan for objc_msgSend call sites and resolve "
                  f"{len(self.selector_map)} known selectors")
            # Show some example resolutions
            example_count = 0
            for sel, impls in sorted(self.selector_map.items()):
                if len(impls) == 1:
                    cls_name, addr, is_cm, _ = impls[0]
                    prefix = "+" if is_cm else "-"
                    print(f"    {sel} -> {prefix}[{cls_name} {sel}] @ 0x{addr:X}")
                    example_count += 1
                    if example_count >= 10:
                        remaining = sum(1 for v in self.selector_map.values() if len(v) == 1)
                        print(f"    ... and {remaining - 10} more unambiguous selectors")
                        break
            ambiguous = sum(1 for v in self.selector_map.values() if len(v) > 1)
            print(f"    {ambiguous} selectors have multiple implementations (comment-annotated)")
            return

        # Find objc_msgSend address(es)
        msgsend_addrs = []
        for name in ["_objc_msgSend", "objc_msgSend"]:
            ea = ida_name.get_name_ea(idaapi.BADADDR, name)
            if ea != idaapi.BADADDR:
                msgsend_addrs.append(ea)

        if not msgsend_addrs:
            print("  objc_msgSend not found in binary")
            return

        xrefs_added = 0
        comments_added = 0

        for msgsend_ea in msgsend_addrs:
            # Iterate all call sites to this objc_msgSend
            for xref in idautils.CodeRefsTo(msgsend_ea, 0):
                # Try to read the selector string from the call site
                # On arm64: x1 is loaded with a selector ref before the BL
                # We look backward for an ADRP+LDR or ADR loading into x1
                sel_str = self._read_selector_at_callsite(xref)
                if not sel_str:
                    continue

                impls = self.selector_map.get(sel_str)
                if not impls:
                    continue

                if len(impls) == 1:
                    # Unambiguous: add direct cross-reference
                    cls_name, impl_addr, is_cm, type_enc = impls[0]
                    prefix = "+" if is_cm else "-"
                    ida_xref.add_cref(xref, impl_addr, ida_xref.fl_CN)
                    # Add inline comment
                    idc.set_cmt(xref, f"-> {prefix}[{cls_name} {sel_str}]", 0)
                    xrefs_added += 1
                else:
                    # Ambiguous: add comment listing candidates
                    candidates = []
                    for cls_name, impl_addr, is_cm, _ in impls[:5]:
                        prefix = "+" if is_cm else "-"
                        candidates.append(f"{prefix}[{cls_name} {sel_str}]")
                    if len(impls) > 5:
                        candidates.append(f"... +{len(impls) - 5} more")
                    idc.set_cmt(xref, f"-> {' | '.join(candidates)}", 0)
                    comments_added += 1

        self.stats["xrefs_added"] = xrefs_added
        self.stats["comments_added"] += comments_added
        print(f"  Added {xrefs_added} direct xrefs, {comments_added} disambiguation comments")

    def _read_selector_at_callsite(self, call_ea: int) -> str | None:
        """Try to read the selector string loaded into x1 at a call site.

        Looks backward from the call instruction for the selector reference.
        This handles common arm64 patterns:
          ADRP x1, selref@PAGE
          LDR  x1, [x1, selref@PAGEOFF]
          BL   _objc_msgSend
        """
        if not IDA_AVAILABLE:
            return None

        # Walk backward up to 10 instructions looking for x1 setup
        ea = call_ea
        for _ in range(10):
            ea = idc.prev_head(ea)
            if ea == idaapi.BADADDR:
                break

            # Check if this instruction writes to x1
            mnem = idc.print_insn_mnem(ea)
            if not mnem:
                continue

            # LDR x1, [addr] — the addr points to a selref which contains a pointer to the name
            if mnem in ("LDR", "ADRP"):
                # Try to get the operand value — IDA resolves selector refs
                for op_idx in range(3):
                    op_val = idc.get_operand_value(ea, op_idx)
                    if op_val and op_val != idaapi.BADADDR:
                        # Try to read the string at this address or pointed-to address
                        name = ida_name.get_name(op_val)
                        if name and name.startswith("sel_"):
                            return name[4:]  # strip "sel_" prefix
                        # Try reading the selector name from the referred data
                        ref_str = idc.get_strlit_contents(op_val)
                        if ref_str:
                            return ref_str.decode("utf-8") if isinstance(ref_str, bytes) else ref_str

            # Direct reference with selector name in operand
            disasm = idc.GetDisasm(ea)
            if disasm and "selRef_" in disasm:
                # Extract selector name from "selRef_selectorName"
                idx = disasm.index("selRef_")
                sel_part = disasm[idx + 7:].split()[0].split(",")[0].split("]")[0]
                if sel_part:
                    return sel_part.replace("_", ":")  # rough heuristic

        return None

    def _add_class_comments(self, dry_run: bool):
        """Add comments with class hierarchy, protocols, and category info."""
        for cls in self.classes:
            if isinstance(cls, str):
                continue
            class_name = cls["name"]
            superchain = cls.get("superchain", [])
            protocols = cls.get("protocols", [])

            if not superchain and not protocols:
                continue

            # Build comment — protocols now have method details
            lines = [f"Class: {class_name}"]
            if superchain:
                lines.append(f"Inherits: {' -> '.join(superchain)}")

            for proto in protocols:
                if isinstance(proto, dict):
                    proto_name = proto.get("name", "?")
                    req_methods = proto.get("requiredInstanceMethods", [])
                    opt_methods = proto.get("optionalInstanceMethods", [])
                    inherits = proto.get("inheritsFrom", [])
                    line = f"Protocol: {proto_name}"
                    if inherits:
                        line += f" (inherits: {', '.join(inherits)})"
                    if req_methods:
                        line += f" — required: {', '.join(m['selector'] for m in req_methods[:5])}"
                        if len(req_methods) > 5:
                            line += f" +{len(req_methods) - 5} more"
                    lines.append(line)
                else:
                    lines.append(f"Protocol: {proto}")

            comment = "\n".join(lines)

            # Find the first method to attach the comment to
            first_imp = None
            for method in cls.get("instanceMethods", []) + cls.get("classMethods", []):
                addr = int(method.get("imp", "0x0"), 16)
                if addr > 0 and (first_imp is None or addr < first_imp):
                    first_imp = addr

            if first_imp is None:
                continue

            ida_addr = self.runtime_to_ida(first_imp)

            if dry_run:
                chain_str = " -> ".join([class_name] + superchain)
                proto_names = []
                for p in protocols:
                    proto_names.append(p["name"] if isinstance(p, dict) else p)
                print(f"  {class_name} @ 0x{ida_addr:X}: {chain_str}")
                if proto_names:
                    print(f"    Protocols: {', '.join(proto_names)}")
                continue

            if not IDA_AVAILABLE:
                continue

            idc.set_func_cmt(ida_addr, comment, 0)
            self.stats["comments_added"] += 1

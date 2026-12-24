"""IDA APIs and capability flags shared by the runtime importer."""


# ---- IDA API imports (only available inside IDA) ----

def _check_ida():
    try:
        import idaapi
        return True
    except ImportError:
        return False

IDA_AVAILABLE = _check_ida()

if IDA_AVAILABLE:
    import idaapi
    import idautils
    import idc
    import ida_name
    import ida_struct
    import ida_typeinf
    import ida_bytes
    import ida_funcs
    import ida_nalt
    import ida_enum
    import ida_xref
    import ida_auto
    try:
        import ida_dirtree
        HAS_DIRTREE = True
    except ImportError:
        HAS_DIRTREE = False  # IDA < 7.7
    try:
        import ida_hexrays
        HAS_HEXRAYS = True
    except ImportError:
        HAS_HEXRAYS = False

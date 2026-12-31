#!/usr/bin/env python3
"""Generates src/ghostty/*.odin from the libghostty-vt C headers.

Usage: scripts/gen/gen_ghostty_bindings.py [upstream/ghostty]

clang parses the headers (no Zig, no library needed), so names, enum values,
field types, sizes and offsets come from a C compiler, not from a guess. The
hand-written parts (macros, inline functions, flag sets) live in
src/ghostty/support.odin; the skip lists below name what is written there.
"""
import json, os, re, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
UP = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.join(ROOT, "upstream/ghostty")
INC = os.path.join(UP, "include")
VT = os.path.join(INC, "ghostty/vt") + "/"
OUT = os.path.join(ROOT, "src/ghostty")

# Written by hand in support.odin as bit sets.
HAND_TYPES = {"GhosttyMods", "GhosttyKittyKeyFlags", "GhosttyStyleFlags", "GhosttyMode", "GhosttyFormatterExtras"}
DISTINCT = {"GhosttyCell", "GhosttyRow"}
HAND_FUNCS = {"ghostty_mode_new", "ghostty_mode_value", "ghostty_mode_ansi"}  # inline in the header
SKIP_FILES = {"wasm.h"}
KEYWORDS = {"in", "map", "context", "enum", "struct", "proc", "string", "union", "where", "when", "distinct"}
BASE = {"void": None, "bool": "bool", "_Bool": "bool", "char": "u8", "uint8_t": "u8", "int8_t": "i8",
        "uint16_t": "u16", "int16_t": "i16", "uint32_t": "u32", "int32_t": "i32", "uint64_t": "u64",
        "int64_t": "i64", "size_t": "uint", "uintptr_t": "uintptr", "intptr_t": "int", "int": "i32", "float": "f32", "double": "f64",
        "unsigned int": "u32"}


def clang_ast(text):
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "a.c")
        with open(path, "w") as f:
            f.write(text)
        return json.loads(subprocess.run(
            ["clang", "-fsyntax-only", "-target", "arm64-apple-macos13", "-I" + INC,
             "-Xclang", "-ast-dump=json", path], check=True, capture_output=True).stdout)


def resolve_files(ast):
    # clang prints "file" only when it changes, so follow it in print order.
    cur = [None]

    def walk(n):
        if isinstance(n, dict):
            if "file" in n:
                cur[0] = n["file"]
            if "offset" in n:
                n["_f"] = cur[0]
            for k, v in list(n.items()):
                if k != "includedFrom":
                    walk(v)
        elif isinstance(n, list):
            for v in n:
                walk(v)
    walk(ast)


def ada(camel):
    s = re.sub(r"^Ghostty", "", camel)
    s = re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", s)
    s = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1_\2", s)
    return "_".join(p[:1].upper() + p[1:] for p in s.split("_"))


def ada_const(name):
    s = "_".join(p[:1] + p[1:].lower() for p in name.split("_"))
    return "_" + s if s[0].isdigit() else s


sources = {}


def source(path):
    if path not in sources:
        with open(path, "rb") as f:
            sources[path] = f.read()
    return sources[path]


def begin(node):
    b = node["range"]["begin"]
    return b.get("expansionLoc", b)


def end(node):
    e = node["range"]["end"]
    e = e.get("expansionLoc", e)
    return e["offset"] + e["tokLen"]


def doc_before(node, after=None):
    """The /** */ comment right before a declaration, or a /**< */ after it."""
    src = source(begin(node)["_f"])
    head = src[:begin(node)["offset"]].decode("utf-8", "replace")
    head = re.sub(r"(GHOSTTY_API|extern|typedef|\s)+$", "", head)
    if head.endswith("*/"):
        i = head.rfind("/**")
        if i >= 0 and "*/" not in head[i:-2] and not head[i:].startswith("/**<"):
            return clean(head[i + 3:-2])
    tail = src[end(node):end(node) + 400].decode("utf-8", "replace")
    m = re.match(r"[ \t]*[,;]?[^\n]*?/\*\*<(.*?)\*/", tail, re.S)
    if m and "\n" not in tail[:m.start(1)]:
        return clean(m.group(1))
    return []


def clean(text):
    lines = [re.sub(r"^\s*\* ?", "", l).rstrip() for l in text.split("\n")]
    out, code = [], False
    for l in lines:
        if re.search(r"@code|^```", l.strip()) and not code:
            code = True
            continue
        if code:
            code = not re.search(r"@endcode|^```", l.strip())
            continue
        l = re.sub(r"\s*@ingroup \w+", "", l.strip())
        l = re.sub(r"@(p|ref|c)\s+", "", l)
        if re.match(r"@(file|snippet|see|name|addtogroup|defgroup|\{|\})", l):
            continue
        out.append(l)
    paras, cur = [], []
    for l in out + [""]:
        if not l:
            if cur:
                paras.append(" ".join(cur))
            cur = []
        elif l.startswith("@") and cur:
            paras.append(" ".join(cur))
            cur = [l]
        else:
            cur.append(l)
    keep = []
    for i, p in enumerate(paras):
        if p.startswith("@return"):
            keep.append("Returns " + p[8:].strip())
        elif p.startswith("@"):
            continue
        elif i == 0 or re.search(r"\b(Output|Input) type|\bvalue:|\bowned?\b|\bborrow|\bvalid (until|only|for)|\bmust\b|\bfree", p):
            keep.append(p)
    return keep


def emit_doc(paras, ind):
    res = []
    for i, p in enumerate(paras):
        if i:
            res.append(ind + "//")
        line = ""
        for w in p.split():
            if line and len(line) + len(w) + 1 > 100:
                res.append(ind + "// " + line)
                line = w
            else:
                line = (line + " " + w).strip()
        res.append(ind + "// " + line)
    return res


def pname(n):
    return n + "_" if n in KEYWORDS else n


handles = set()
known = set()
funcptrs = set()


def odin_type(c, multi=False):
    c = re.sub(r"\b(const|struct|enum)\b", "", c)
    c = re.sub(r"\s+", " ", c).strip()
    m = re.match(r"^(.*?)\s*\[(\d+)\]$", c)
    if m:
        return "[%s]%s" % (m.group(2), odin_type(m.group(1)))
    if c.endswith("*"):
        inner = c[:-1].strip()
        if inner == "void":
            return "rawptr"
        if inner == "char" and not multi:
            return "cstring"
        return ("[^]" if multi else "^") + odin_type(inner)
    if c in BASE:
        return BASE[c]
    if c.startswith("Ghostty"):
        known.add(c)
        return ada(c)
    raise SystemExit("unknown C type: " + c)


def is_multi(name, ctype, names, i):
    if "*" not in ctype or "GhosttyAllocator" in ctype:
        return False
    if name in ("keys", "values", "buf", "buffer", "palette", "bytes"):
        return True
    if re.search(r"\bout_", name) or name.startswith("out"):
        # `T** out_ptr` returns one pointer; the pointee is what repeats.
        return False
    follow = names[i + 1] if i + 1 < len(names) else ""
    return bool(re.search(r"(^|_)(len|cap|capacity|count)$", follow)) and follow not in ("out_len",)


def params(pairs, func=None):
    names = [n for n, _ in pairs]
    out = []
    for i, (n, t) in enumerate(pairs):
        # Buffers come as (count, keys, values) or (ptr, len).
        ty = odin_type(t, is_multi(n, t, names, i))
        if re.fullmatch(r"uint8_t\s*\*\s*\*", t.strip()):
            ty = "^[^]u8"
        ty = PARAM_TYPES.get((func, n), ty)
        out.append("%s: %s" % (pname(n), ty))
    return ", ".join(out)


def parse_proc(text):
    """`ret (*Name)(params)` source text -> (ret, name, [(name, type)])."""
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.S)
    text = re.sub(r"//[^\n]*", " ", text)
    text = re.sub(r"\s+", " ", text).strip().rstrip(";").strip()
    text = re.sub(r"^typedef ", "", text)
    m = re.match(r"^(.*?)\(\s*\*\s*(\w+)\s*\)\s*\((.*)\)$", text)
    if not m:
        raise SystemExit("cannot parse function pointer: " + text)
    ps = []
    for p in m.group(3).split(","):
        p = p.strip()
        if p in ("", "void"):
            continue
        q = re.match(r"^(.*?)(\w+)$", p)
        ps.append((q.group(2), q.group(1).strip()))
    return m.group(1).strip(), m.group(2), ps


def proc_type(ret, ps):
    r = odin_type(ret)
    return 'proc "c" (%s)%s' % (params(ps), " -> " + r if r else "")


def src_text(node):
    return source(begin(node)["_f"])[begin(node)["offset"]:end(node)].decode()


def common_prefix(names):
    toks = [n.split("_") for n in names]
    n = 0
    while all(len(t) > n + 1 for t in toks) and len({t[n] for t in toks}) == 1:
        n += 1
    return "_".join(toks[0][:n]) + "_"


# (function, parameter) -> type, where the header states the shape in words only.
PARAM_TYPES = {
    ("ghostty_sgr_set_params", "params"): "[^]u16",
    ("ghostty_sgr_set_params", "separators"): "[^]u8",
    ("ghostty_sgr_unknown_full", "ptr"): "^[^]u16",
    ("ghostty_sgr_unknown_partial", "ptr"): "^[^]u16",
    ("ghostty_color_palette_default", "out"): "^[256]Color_Rgb",
    ("ghostty_color_palette_generate", "base"): "^[256]Color_Rgb",
    ("ghostty_color_palette_generate", "out"): "^[256]Color_Rgb",
}
RETURN_TYPES = {"ghostty_alloc": "[^]u8", "ghostty_color_x11_names": "[^]Color_X11_Entry"}

# Enums whose values share a token that belongs to the value, or with one value.
ENUM_PREFIX = {}


def main():
    ast = clang_ast("#include <ghostty/vt.h>\n")
    resolve_files(ast)
    files, order = {}, []
    decls = ast["inner"]
    records = {}
    for i, n in enumerate(decls):
        loc = n["loc"].get("expansionLoc", n["loc"])
        f = loc.get("_f") or ""
        if not f.startswith(VT) or f[len(VT):] in SKIP_FILES:
            continue
        name = f[len(VT):]
        if name not in files:
            files[name] = []
            order.append(name)
        files[name].append((i, n))
        if n["kind"] in ("RecordDecl", "EnumDecl"):
            records[n["id"]] = n

    structs = []  # (c name, fields)
    out = {}
    enum_count = func_count = 0
    for fname in order:
        lines, fns = [], []
        for i, n in files[fname]:
            k = n["kind"]
            if k == "FunctionDecl":
                if n["name"] in HAND_FUNCS:
                    continue
                if n.get("storageClass") == "static":
                    raise SystemExit("inline function not written by hand: " + n["name"])
                ps = [(p["name"], p["type"]["qualType"]) for p in n.get("inner", []) if p["kind"] == "ParmVarDecl"]
                ret = RETURN_TYPES.get(n["name"]) or odin_type(n["type"]["qualType"].split("(")[0].strip())
                fns += emit_doc(doc_before(n), "\t")
                fns.append("\t%s :: proc(%s)%s ---" % (n["name"][8:], params(ps, n["name"]), " -> " + ret if ret else ""))
                fns.append("")
                func_count += 1
                continue
            if k != "TypedefDecl":
                continue
            cname = n["name"]
            if cname in HAND_TYPES:
                continue
            doc = emit_doc(doc_before(n), "")
            qt = n["type"]["qualType"]
            name = ada(cname)
            owned = n.get("inner", [{}])[0]
            rec = None
            if re.match(r"^(const )?struct \w+ ?\*$", qt):
                handles.add(cname)
                lines += doc + ["%s :: distinct rawptr" % name, ""]
                continue
            if "ownedTagDecl" in owned:
                rec = records.get(owned["ownedTagDecl"]["id"])
            else:
                m = re.match(r"^(struct|enum|union) (\w+)$", qt)
                if m:
                    c = [r for r in records.values() if r.get("name") == m.group(2) and r.get("inner")]
                    rec = c[0] if c else None
            if rec is None and "(*)" in qt:
                r, _, ps = parse_proc(src_text(n))
                funcptrs.add(cname)
                lines += doc + ["%s :: #type %s" % (name, proc_type(r, ps)), ""]
                continue
            if rec is None:
                lines += doc + ["%s :: %s%s" % (name, "distinct " if cname in DISTINCT else "", odin_type(qt)), ""]
                continue
            # `typedef struct X X;` comes before the definition of X.
            if not rec.get("inner"):
                rec = next(r for r in records.values() if r.get("name") == rec["name"] and r.get("inner"))
                doc = emit_doc(doc_before(rec), "") or doc
            # The comment of an anonymous record sits before the typedef keyword.
            if not doc:
                doc = emit_doc(doc_before(rec), "")
            if rec["kind"] == "EnumDecl":
                vals, nxt = [], 0
                for c in rec["inner"]:
                    if c["kind"] != "EnumConstantDecl":
                        continue
                    if c.get("inner"):
                        nxt = int(find_value(c["inner"][0]))
                    vals.append((c, nxt))
                    nxt += 1
                real = [(c, v) for c, v in vals if v != 2147483647]
                assert len(real) == len(vals) - 1, cname
                pre = ENUM_PREFIX.get(cname) or common_prefix([c["name"] for c, _ in real])
                lines += doc + ["%s :: enum i32 {" % name]
                for c, v in real:
                    lines += emit_doc(doc_before(c), "\t")
                    lines.append("\t%s = %d," % (ada_const(c["name"][len(pre):]), v))
                    enum_count += 1
                lines += ["}", ""]
            else:
                fields = [c for c in rec["inner"] if c["kind"] == "FieldDecl"]
                names = [c["name"] for c in fields]
                lines += doc + ["%s :: struct%s {" % (name, " #raw_union" if rec["tagUsed"] == "union" else "")]
                for j, c in enumerate(fields):
                    t = c["type"]["qualType"]
                    lines += emit_doc(doc_before(c), "\t")
                    if "(*)" in t:
                        r, _, ps = parse_proc(src_text(c))
                        ty = proc_type(r, ps)
                    else:
                        ty = odin_type(t, is_multi(c["name"], t, names, j) or c["name"] == "ptr")
                    lines.append("\t%s: %s," % (pname(c["name"]), ty))
                lines += ["}", ""]
                structs.append((fname, cname, names))
        out[fname] = (lines, fns)

    layout = "#include <ghostty/vt.h>\n#include <stddef.h>\n"
    for _, s, fs in structs:
        layout += "enum { SIZE_%s = sizeof(%s), ALIGN_%s = _Alignof(%s)" % (s, s, s, s)
        for f in fs:
            layout += ", OFF_%s__%s = offsetof(%s, %s)" % (s, f, s, f)
        layout += " };\n"
    vals = {}
    for n in clang_ast(layout)["inner"]:
        if n["kind"] == "EnumDecl":
            for c in n["inner"]:
                if c.get("name", "").split("_")[0] in ("SIZE", "ALIGN", "OFF"):
                    vals[c["name"]] = int(find_value(c["inner"][0]))

    os.makedirs(OUT, exist_ok=True)
    for fname in order:
        lines, fns = out[fname]
        if not lines and not fns:
            continue
        text = ["// Ported from ghostty/include/ghostty/vt/%s (MIT)" % fname,
                "// Generated by scripts/gen/gen_ghostty_bindings.py. Do not edit.", "package ghostty", ""]
        text += lines
        if fns:
            text += ['@(default_calling_convention = "c", link_prefix = "ghostty_")', "foreign lib {"]
            text += fns[:-1] + ["}", ""]
        mine = [(s, fs) for f, s, fs in structs if f == fname]
        if mine:
            text.append("// Layout on 64-bit targets, as clang computes it from the header.")
            text.append("when size_of(rawptr) == 8 {")
            for s, fs in mine:
                n = ada(s)
                text.append("\t#assert(size_of(%s) == %d && align_of(%s) == %d)" % (n, vals["SIZE_" + s], n, vals["ALIGN_" + s]))
                for f in fs:
                    if vals["OFF_%s__%s" % (s, f)]:
                        text.append("\t#assert(offset_of(%s, %s) == %d)" % (n, pname(f), vals["OFF_%s__%s" % (s, f)]))
            text += ["}", ""]
        path = os.path.join(OUT, fname[:-2].replace("/", "_") + ".odin")
        with open(path, "w") as f:
            f.write("\n".join(text).rstrip() + "\n")
        print("%-28s %5d lines" % (os.path.basename(path), len(text)))
    print("%d functions, %d enum values, %d structs, %d handles, %d callback types"
          % (func_count, enum_count, len(structs), len(handles), len(funcptrs)))


def find_value(n):
    if "value" in n:
        return n["value"]
    return find_value(n["inner"][0])


main()

"""Shared by the highlights generators: reads the upstream WAT program and infers what Odin needs.

Loads every module of @pierre/highlights (all lexers, whatever is emitted), so the inferred types of
shared procedures and state do not depend on which lexers are ported.
"""
import glob
import os
import re

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PACKAGES = ROOT + "/upstream/pierre/packages/"
OUT = ROOT + "/src/highlights/"

ODIN_KEYWORDS = set("""asm auto_cast bit_field bit_set break case cast context continue defer distinct do dynamic else
enum fallthrough false for foreign if import in map matrix not_in or_else or_return or_break or_continue package proc
return struct switch transmute true typeid union using when where nil cap size_of type_of min max abs clamp string rune
int uint u8 u16 u32 u64 h match len raw_data append delete new make bool any""".split())


class Atom(str):
    pre = ()
    post = None


class Node(list):
    """One parenthesised form; comments hang on the form that follows them."""

    pre = ()
    post = None
    tail = ()

    @property
    def head(self):
        return self[0] if self and isinstance(self[0], str) else ""


def form(*items):
    return Node(items)


TOKEN = re.compile(r'\s*(?:(;;[^\n]*)|("(?:[^"\\]|\\.)*")|([()])|([^\s()";]+))')


def parse(text):
    root, stack, pre, pos = Node(), [], [], 0
    cur, last_end_line = root, -1
    # Lexers registered at run time are WebAssembly modules upstream; Hypercode compiles its lexers in.
    text = re.sub(r"    ;; IDs from 256 are lexers that the host registered\n    \(if .*?\(return\)\)\)\n", "", text, flags=re.S)
    text = text.replace("    (global.set $fenceState (i32.const 0))\n", "").replace("$embedLanguageByName", "$languageByName")
    text = re.sub(r"^  \(;;.*?;;\)$", lambda m: "\n" * m[0].count("\n"), text.rstrip(), flags=re.S | re.M)
    line = 1
    while pos < len(text):
        m = TOKEN.match(text, pos)
        if not m:
            raise SyntaxError(text[pos : pos + 80])
        start = m.start(m.lastindex)
        line += text.count("\n", pos, start)
        pos = m.end()
        comment, string, paren, word = m.groups()
        if comment is not None:
            body = comment[2:].strip()
            if last_end_line == line and len(cur) and not isinstance(cur[-1], str) or last_end_line == line and cur.head in ("group", "local", "case"):
                target = cur[-1] if not isinstance(cur[-1], str) else cur
                target.post = body
            elif last_end_line == line and len(cur) and cur.head in ("enum",):
                cur[-1].post = body
            else:
                pre.append(body)
            continue
        if paren == "(":
            n = Node()
            n.pre, pre = pre, []
            n.line = line
            cur.append(n)
            stack.append(cur)
            cur = n
        elif paren == ")":
            cur.tail, pre = pre, []
            cur = stack.pop()
            last_end_line = line
        else:
            a = Atom(string if string is not None else word)
            a.pre, pre = pre, []
            cur.append(a)
            last_end_line = line
    return root


def snake(name):
    name = name.lstrip("$").replace(".", "_").replace("-", "_")
    name = re.sub(r"(?<=[a-z0-9])(?=[A-Z])", "_", name)
    name = re.sub(r"(?<=[A-Z])(?=[A-Z][a-z])", "_", name)
    return name.lower()


def ada(name):
    return "_".join(p.capitalize() for p in snake(name).split("_"))


def lang_file(module):
    """langs/go -> lang_go.odin. Odin reads a `_js` suffix as a build target and would skip the file."""
    name = snake(module.split("/")[-1])
    return f"lang_{'javascript' if name == 'js' else name}.odin"


def safe(name):
    return name + "_" if name in ODIN_KEYWORDS else name


def wat_string(raw):
    out, i, s = [], 0, raw[1:-1]
    named = {"n": 10, "t": 9, "r": 13, '"': 34, "'": 39, "\\": 92}
    while i < len(s):
        if s[i] != "\\":
            out.append(ord(s[i]))
            i += 1
        elif s[i + 1] in named:
            out.append(named[s[i + 1]])
            i += 2
        else:
            out.append(int(s[i + 1 : i + 3], 16))
            i += 3
    return bytes(out)


# Procedures written by hand, or renamed because the upstream name is noise in Odin.
RENAME = {
    "$languageByName": "language_by_name_at",
    "$emitTok": "emit",
    "$emitGap": "emit_gap",
    "$lexIsDigit": "is_digit",
    "$lexIsSpace": "is_space",
    "$lexIsHex": "is_hex",
    "$lexIsIdentStart": "is_ident_start",
    "$lexIsNameStart": "is_name_start",
    "$lexIsIdentContinue": "is_ident_continue",
    "$templateByte": "byte_in_range",
}

# Globals and regions with another home than `h.<snake name>`.
# region: (field or constant, element bytes, element type); element 0 = inside the source buffer.
REGIONS = {
    "$mem.streamDelimiter": ("DELIMITER", 0, None),
    "$mem.lexLowerScratch": ("LOWER_SCRATCH", 0, None),
    "$mem.jsonStack": ("json_stack", 1, "bool"),
    "$mem.tomlStack": ("toml_stack", 1, "bool"),
    "$mem.bloodStack": ("blood_stack", 2, "u16"),
    "$mem.jsBracketStack": ("js_bracket_stack", 1, "u8"),
    "$mem.jsTemplateBracketStack": ("js_template_bracket_stack", 4, "u32"),
    "$mem.jsTemplateFn": ("js_template_fn", 4, "u32"),
    "$mem.jsxStack": ("jsx_stack", 4, "u32"),
    "$mem.markdownFenceStack": ("markdown_fence_stack", 4, "u32"),
    "$mem.bslFold": ("BSL_FOLD", 1, "data"),
}


class Func:
    def __init__(self, node, file):
        self.node, self.file = node, file
        self.name = node[1]
        self.pre = node.pre
        self.params, self.locals, self.result, body = [], [], None, []
        self.local_comments = {}
        for part in node[2:]:
            if isinstance(part, Node) and part.head == "param":
                self.params += [(part[i], part[i + 1]) for i in range(1, len(part), 2)]
            elif isinstance(part, Node) and part.head == "result":
                self.result = part[1]
            elif isinstance(part, Node) and part.head == "local":
                self.locals.append((part[1], part[2]))
                if part.pre or part.post:
                    self.local_comments[part[1]] = list(part.pre) + ([part.post] if part.post else [])
            else:
                body.append(part)
        self.body = body
        self.tail = node.tail
        self.types = dict(self.params + self.locals)


class Program:
    def __init__(self):
        self.funcs, self.globals, self.enums, self.tables = {}, {}, {}, {}
        self.regions, self.enum_maps, self.bitsets, self.data = {}, {}, {}, {}
        self.languages, self.variants, self.keyword_words = [], {}, []
        self.imports, self.file_comments = {}, {}
        files = sorted(glob.glob(PACKAGES + "wat-tools/wat/*.wat")) + sorted(
            f for f in glob.glob(PACKAGES + "highlights/src/**/*.wat", recursive=True)
            if os.path.basename(f) not in ("lexer.wat",)
        )
        for f in files:
            self.load(f)
        self.lexers = self.read_lexers()
        self.captured = self.read_captured()
        # The theme emitter, the live tokenizer and the exports are written by hand in Odin.
        for name in [n for n, f in self.funcs.items() if f.file in ("live", "emitter", "output", "records")]:
            self.funcs[name].body = None
        for name in ("$highlight", "$highlightStream"):
            self.funcs[name].body = None
        self.expand_variants()
        self.fold()
        self.infer()

    def load(self, path):
        base = os.path.basename(path)[:-4]
        if path.endswith("/langs/" + base + ".wat"):
            base = "langs/" + base
        module = parse(open(path).read())[0]
        for n in module[1:]:
            if not isinstance(n, Node):
                continue
            h = n.head
            if h == "func":
                if isinstance(n[1], Node):  # (func (export "x") ...)
                    n[1] = Atom("$" + n[1][1][1:-1])
                self.funcs.setdefault(n[1], Func(n, base))
            elif h == "import" and len(n) == 4 and isinstance(n[3], Node) and n[3].head == "func":
                f = Func(n[3], "host")
                f.body = None
                self.funcs[f.name] = f
            elif h == "global" and isinstance(n[1], str):
                mut = isinstance(n[2], Node)
                self.globals[n[1]] = dict(
                    type=n[2][1] if mut else n[2], init=n[3], file=base, mut=mut,
                    comment=list(n.pre) + ([n.post] if n.post else []),
                )
            elif h == "enum":
                self.enums[n[1]] = [(m[1:-1], m.pre, m.post) for m in n[2:]]
            elif h == "enum-map":
                self.enum_maps[n[1]] = dict(enum=n[2], default=n[4], file=base, node=n, values=[v for v in n[5:] if isinstance(v, Node)])
            elif h == "bitset":
                self.bitsets[n[1]] = dict(enum=n[2], file=base, node=n, sets=n[4:])
            elif h == "keyword-table":
                self.tables[n[1]] = dict(file=base, node=n, groups=[g for g in n if isinstance(g, Node) and g.head == "group"])
            elif h == "memory-region":
                self.regions[n[1]] = dict(size=int(n[2]), file=base, comment=list(n.pre))
            elif h == "data":
                self.data[n[1][1]] = dict(file=base, bytes=b"".join(wat_string(s) for s in n[2:]))
            elif h == "func-variant":
                self.variants[n[1]] = dict(base=n[2], file=base, node=n,
                    globals=[(g[1], g[2]) for g in n[3:] if g.head == "global"],
                    calls={c[1]: c[2] for c in n[3:] if c.head == "call"})
            elif h == "language-table":
                self.languages = [(l[1][1:-1], l[2], [a[1:-1] for a in l[3:]]) for l in n[1:]]
        # A module comment documents the whole file when nothing else claims it.
        self.enum_value = {k: {m[0]: i for i, m in enumerate(v)} for k, v in self.enums.items()}
        self.enum_value["$Language"] = {l[0]: i for i, l in enumerate(self.languages)}

    def read_lexers(self):
        src = open(PACKAGES + "wat-tools/highlights.ts").read()
        part = src[src.index("const lexers = new Set([") :]
        return set(re.findall(r"'(\$\w+)'", part[: part.index("]);")]))

    def read_captured(self):
        def gets(n, out):
            if isinstance(n, Node):
                if n.head == "global.get":
                    out.append(n[1])
                for c in n:
                    gets(c, out)
            return out

        return [g for g in dict.fromkeys(gets(self.funcs["$lvCaptureBlob"].node, [])) if g not in ("$streamStateLo", "$streamStateHi")]

    def expand_variants(self):
        def swap(n, calls, name):
            if not isinstance(n, Node):
                return n
            out = Node(swap(c, calls, name) for c in n)
            out.pre, out.post, out.tail = n.pre, n.post, n.tail
            if out.head == "call" and out[1] in calls:
                out[1] = calls[out[1]]
            return out

        self.alias, self.wrappers = {}, {}
        for name, v in self.variants.items():
            if v["globals"]:
                self.wrappers[name] = v
                for g, _ in v["globals"]:
                    self.globals[g]["mut"] = True  # the variant sets it around the base
            elif not v["calls"]:
                self.alias[name] = v["base"]
        for name, v in self.variants.items():
            base = self.funcs.get(v["base"])
            if name in self.wrappers:
                f = Func(base.node, v["file"])
                f.name, f.pre, f.wrapper = name, v["node"].pre, v
                f.body = [form("call", v["base"], *[form("local.get", p) for p, _ in f.params])]
                f.locals = []
                self.funcs[name] = f
            elif v["calls"]:
                n = swap(base.node, v["calls"], name)
                n[1] = Atom(name)
                f = Func(n, v["file"])
                f.pre = v["node"].pre
                self.funcs[name] = f
        for f in self.funcs.values():
            if f.body:
                f.body = [swap(n, self.alias, "") for n in f.body]

    # --- constant folding: the combined build has no external embedding ---
    def const(self, n):
        if isinstance(n, Node) and n.head == "i32.const" and re.fullmatch(r"-?\d+", n[1]):
            return int(n[1])
        return None

    def fold(self):
        for f in self.funcs.values():
            if f.body:
                f.body = self.fold_seq(f.body)

    def fold_seq(self, nodes):
        out = []
        for n in nodes:
            r = self.fold_node(n)
            if r is None:
                continue
            if isinstance(r, Node) and r.head == "local.set" and len(r) == 2:  # value left on the stack
                r.append(out.pop())
            if isinstance(r, list) and not isinstance(r, Node):
                if r and n.pre and isinstance(r[0], Node):
                    r[0].pre = list(n.pre) + list(r[0].pre)
                out += r
            else:
                out.append(r)
        return out

    def fold_node(self, n):
        if not isinstance(n, Node):
            return n
        h = n.head
        if h == "if" and isinstance(n[1], str):  # a labelled `if` is a block around it
            inner = Node(["if"] + n[2:])
            inner.tail = n.tail
            block = form("block", n[1], inner)
            block.pre = n.pre
            return self.fold_node(block)
        if h == "global.get" and n[1] == "$externalEmbedding":
            return form("i32.const", Atom("0"))
        if h == "if":
            parts = [p for p in n[1:] if not (isinstance(p, Node) and p.head == "result")]
            c = self.const(self.fold_node(parts[0]))
            if c is not None:
                arm = next((p for p in parts[1:] if p.head == ("then" if c else "else")), None)
                return self.fold_seq(arm[1:]) if arm is not None else []
        kids = self.fold_seq(n[1:])
        out = Node([n[0]] + kids) if n and isinstance(n[0], str) else Node(self.fold_seq(n))
        out.pre, out.post, out.tail = n.pre, n.post, n.tail
        if h in ("i32.and", "i32.or", "i32.eqz") :
            cs = [self.const(k) for k in kids]
            if h == "i32.eqz" and cs[0] is not None:
                return form("i32.const", Atom(str(int(cs[0] == 0))))
            if h == "i32.and" and 0 in cs:
                return form("i32.const", Atom("0"))
            if h == "i32.or" and 0 in cs:
                return kids[1 - cs.index(0)]
        if h == "select" and self.const(kids[2]) is not None:
            return kids[0] if self.const(kids[2]) else kids[1]
        return out

    # --- inference ---
    CMP = re.compile(r"(i32|i64)\.(eq|ne|eqz|lt_u|gt_u|le_u|ge_u|lt_s|gt_s|le_s|ge_s)$")

    def walk(self, n, visit):
        if isinstance(n, Node):
            visit(n)
            for c in n:
                self.walk(c, visit)

    def region_of(self, n, f=None, depth=0):
        """The non-source region an address points into, or None."""
        if not isinstance(n, Node) or depth > 6:
            return None
        h = n.head
        if h == "i32.const":
            m = re.match(r"(\$mem\.\w+)", n[1])
            if m and m[1] in REGIONS and REGIONS[m[1]][1]:
                return m[1]
        elif h in ("i32.add", "i32.sub"):
            return self.region_of(n[1], f, depth + 1) or (self.region_of(n[2], f, depth + 1) if h == "i32.add" else None)
        elif h == "local.get" and f is not None:
            return f.regions.get(n[1])
        elif h == "call" and n[1] in self.funcs:
            return self.funcs[n[1]].region_result
        return None

    def infer(self):
        funcs = [f for f in self.funcs.values()]
        for f in funcs:
            f.regions, f.region_result = {}, None
        for _ in range(3):
            for f in funcs:
                if not f.body:
                    continue
                if f.result == "i32" and isinstance(f.body[-1], Node):
                    f.region_result = self.region_of(f.body[-1], f)

                def sets(n):
                    if n.head in ("local.set", "local.tee"):
                        r = self.region_of(n[2], f)
                        if r:
                            f.regions[n[1]] = r

                for n in f.body:
                    self.walk(n, sets)
        # optimistic booleans: demote anything that receives a non-boolean value
        self.bool_global = {g for g, d in self.globals.items() if d["type"] == "i32" and d["mut"] and d["init"][1] in ("0", "1")}
        self.bool_result = {f.name for f in funcs if f.result == "i32" and f.body and f.region_result is None}
        called, heads = set(), ("local.set", "local.tee", "global.set", "call", "return", "i32.sub")
        for f in funcs:
            f.sites = []
            for n in f.body or []:
                self.walk(n, lambda n: f.sites.append(n) if n.head in heads else None)
            called |= {n[1] for n in f.sites if n.head == "call"}
        for f in funcs:
            f.bools = {v for v, t in f.types.items() if t == "i32" and v not in f.regions}
            if f.body is None or f.name not in called:
                f.bools -= {p for p, _ in f.params if (f.name, p) != ("$streamChunk", "$reset")}
            assigned = {n[1] for n in f.sites if n.head in ("local.set", "local.tee")}
            f.bools = {v for v in f.bools if v in assigned or v in dict(f.params)}
        for name in HAND_BOOL_RESULT:
            self.bool_result.add(name)
        while True:
            changed = [False]

            def drop(s, k):
                if k in s:
                    s.discard(k)
                    changed[0] = True

            for f in funcs:
                if not f.body:
                    continue

                def visit(n):
                    h = n.head
                    if h in ("local.set", "local.tee") and n[1] in f.bools and not self.is_bool(n[2], f):
                        drop(f.bools, n[1])
                    elif h == "global.set" and n[1] in self.bool_global and n[1] not in CORE_BOOLS and not self.is_bool(n[2], f):
                        drop(self.bool_global, n[1])
                    elif h == "call" and n[1] in self.funcs:
                        g = self.funcs[n[1]]
                        if n[1] in HAND_PARAMS:
                            return
                        for (p, _), a in zip(g.params, n[2:]):
                            if p in g.bools and not self.is_bool(a, f):
                                drop(g.bools, p)
                    elif h == "return" and len(n) > 1 and f.name in self.bool_result and not self.is_bool(n[1], f):
                        drop(self.bool_result, f.name)
                    elif h == "i32.sub":
                        # arithmetic on a variable: it is a number that happens to stay small
                        for a in n[1:]:
                            if a.head == "local.get" and a[1] in f.bools:
                                drop(f.bools, a[1])

                for n in f.sites:
                    visit(n)
                if f.name in self.bool_result and not self.is_bool(f.body[-1], f):
                    drop(self.bool_result, f.name)
            if not changed[0]:
                break
        for name, params in HAND_PARAMS.items():
            if name in self.funcs:
                f = self.funcs[name]
                f.bools = {p for (p, _), b in zip(f.params, params) if b}
        # effects
        self.impure = {n for n in ("$emitTok", "$emitGap", "$recTok", "$hostFenceLanguage", "$hostFenceLex", "$embedLanguage", "$highlightLang")}
        self.uses_h = set(self.impure) | {"$is_id_start", "$is_id_continue"}
        info = {}
        for f in funcs:
            eff, use, calls = [False], [False], set()

            def visit(n):
                h = n.head
                if h == "global.set" or ".store" in h or h in ("memory.fill", "memory.copy"):
                    eff[0] = use[0] = True
                elif h == "global.get" and self.globals[n[1]]["mut"] or ".load" in h or h.startswith("keyword-table"):
                    use[0] = True
                elif h == "call":
                    calls.add(n[1])

            for n in f.body or []:
                self.walk(n, visit)
            if hasattr(f, "wrapper"):
                eff[0] = use[0] = True
            if f.name in self.lexers:
                use[0] = True
            info[f.name] = (eff[0], use[0], calls)
        for s, k in ((self.impure, 0), (self.uses_h, 1)):
            s |= {n for n, i in info.items() if i[k]}
            while True:
                more = {n for n, i in info.items() if n not in s and i[2] & s}
                if not more:
                    break
                s |= more
        self.uses_h |= HAND_USES_H
        self.info = info

    def is_bool(self, n, f):
        if not isinstance(n, Node):
            return False
        h = n.head
        if self.CMP.match(h) or h in ("byteset.get", "bitset.get", "v128.any_true"):
            return True
        if h == "i32.const":
            return n[1] in ("0", "1")
        if h == "local.get":
            return n[1] in f.bools
        if h == "local.tee":
            return self.is_bool(n[2], f)
        if h == "global.get":
            return n[1] in self.bool_global
        if h == "call":
            return n[1] in self.bool_result
        if h in ("i32.and", "i32.or"):
            a, b = self.is_bool(n[1], f), self.is_bool(n[2], f)
            if h == "i32.and" and (self.const(n[1]) == 1 or self.const(n[2]) == 1):
                return True
            return a and b
        if h == "select":
            return self.is_bool(n[1], f) and self.is_bool(n[2], f)
        if h == "if":
            arms = [a for a in n[1:] if isinstance(a, Node) and a.head in ("then", "else")]
            return len(arms) == 2 and all(self.is_bool(a[-1], f) for a in arms)
        if h == "i32.load8_u":
            r = self.region_of(n[-1], f)
            return r is not None and REGIONS[r][2] == "bool"
        return False


# Signatures of the hand-written core: which parameters are booleans.
HAND_PARAMS = {
    "$emitTok": (0, 0, 0),
    "$emitGap": (0, 0),
    "$recTok": (0, 0),
    "$scanFindSpecial": (0, 0, 0, 1, 1),
    "$scanFind3": (0, 0, 0, 0),
    "$lexFindEither": (0, 0, 0),
    "$lexFindByte": (0, 0),
    "$scanHexRun": (0, 0),
    "$scanIdentRun": (0,),
    "$is_id_start": (0, 0),
    "$is_id_continue": (0, 0),
}
HAND_BOOL_RESULT = {"$is_id_start", "$is_id_continue"}
HAND_USES_H = {"$languageByName", "$isKeyword", "$highlightLang"}
CORE_BOOLS = {"$streaming", "$streamReset", "$streamDepth", "$liveSuspended", "$liveEntering"}


def tokens_name(member):
    return "TOKEN_" + snake(member).upper()


def language_name(member):
    return "LANGUAGE_" + re.sub(r"[^a-z0-9]+", "_", member).upper()


def enum_const(program, text):
    """`$Token.keyword.control+256` -> `TOKEN_KEYWORD_CONTROL + 256`."""
    m = re.fullmatch(r"(\$\w+)\.([\w.-]+?)(?:\+(\d+))?", text)
    if m is None:
        return None
    key, member, add = m.groups()
    if member not in program.enum_value[key]:
        raise KeyError(text)
    name = {"$Token": tokens_name, "$Language": language_name}.get(key, lambda s: snake(key[1:]).upper() + "_" + snake(s).upper())(member)
    return name + (" + " + add if add else "")

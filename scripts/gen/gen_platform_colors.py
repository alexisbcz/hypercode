#!/usr/bin/env python3
"""Generates src/platform/color_registry_data.odin from vscode's theme/common/colors/*.ts.
Run: python3 -I scripts/gen/gen_platform_colors.py"""
import json, pathlib, re

root = pathlib.Path(__file__).resolve().parents[2]
folder = root / "upstream/vscode/src/vs/platform/theme/common/colors"
FILES = ["base", "charts", "confetti", "editor", "input", "list", "menu", "minimap", "misc", "quickpick", "search"]
NAMED = {"white": (255, 255, 255, 1), "black": (0, 0, 0, 1), "red": (255, 0, 0, 1), "blue": (0, 0, 255, 1),
         "green": (0, 255, 0, 1), "cyan": (0, 255, 255, 1), "lightgrey": (211, 211, 211, 1), "transparent": (0, 0, 0, 0)}
CALLS = {"darken", "lighten", "transparent", "withOpacity", "opaque", "oneOf", "ifDefinedThenElse", "lessProminent", "themeColor", "mix"}
TOKEN = re.compile(r"""\s*(?://[^\n]*|/\*.*?\*/|(?P<str>'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*")|(?P<num>\d*\.\d+|\d+)|(?P<id>[A-Za-z_$][\w$]*)|(?P<op>[(){}\[\],:;.=<>|*?!+\-]))""", re.S)


def tokens(text):
    out, pos = [], 0
    text = text.rstrip()
    while pos < len(text):
        m = TOKEN.match(text, pos)
        assert m, text[pos:pos + 80]
        if m.lastgroup:
            out.append((m.lastgroup, m[m.lastgroup]))
        pos = m.end()
    return out


def snake(name):
    return re.sub(r"(?<=[a-z0-9])(?=[A-Z])", "_", name)


def const(name):
    return snake(name).upper()


def parse_hex(h):
    h = h[1:]
    if len(h) in (3, 4):
        h = "".join(c * 2 for c in h)
    v = [int(h[i:i + 2], 16) for i in range(0, len(h), 2)]
    return (v[0], v[1], v[2], round(v[3] / 255, 3) if len(v) == 4 else 1)


class Parser:
    def __init__(self, toks, colors):
        self.t, self.i, self.colors = toks, 0, colors

    def peek(self):
        return self.t[self.i][1] if self.i < len(self.t) else None

    def next(self):
        self.i += 1
        return self.t[self.i - 1]

    def expect(self, v):
        got = self.next()[1]
        assert got == v, (v, got, self.t[max(0, self.i - 12):self.i + 4])

    def args(self):
        self.expect("(")
        out = []
        while self.peek() != ")":
            out.append(self.expr())
            if self.peek() == ",":
                self.next()
        self.expect(")")
        return out

    # Values: ('str', s) ('num', n) ('null',) ('bool', b) ('ref', name) ('color', rgba) ('call', name, args) ('obj', dict)
    def expr(self):
        v = self.primary()
        while self.peek() == ".":
            self.next()
            name = self.next()[1]
            args = self.args()
            if name == "lighten" and v == ("color", NAMED["black"]):
                continue  # scales a lightness of zero
            assert name == "transparent" and v[0] == "color", (name, v)
            r, g, b, a = v[1]
            v = ("color", (r, g, b, round(a * self.number(args[0]), 3)))
        return v

    def number(self, v):
        if v[0] == "num":
            return v[1]
        return self.colors[v[1]][1]

    def primary(self):
        kind, v = self.next()
        if kind == "str":
            body = v[1:-1]
            return ("str", re.sub(r"\\(.)", lambda m: {"n": "\n"}.get(m[1], m[1]), body))
        if kind == "num":
            return ("num", float(v))
        if v == "{":
            d = {}
            while self.peek() != "}":
                key = self.next()[1]
                self.expect(":")
                d[key] = self.array() if self.peek() == "[" else self.expr()
                if self.peek() == ",":
                    self.next()
            self.expect("}")
            if "op" in d:
                assert d["op"] == ("op", "Mix") and set(d) == {"op", "color", "with", "ratio"}, d
                return ("call", "mix", [d["color"], d["with"], d["ratio"]])
            return ("obj", d)
        if v == "null" or v == "undefined":
            return ("null",)
        if v in ("true", "false"):
            return ("bool", v == "true")
        if v == "new":
            cls = self.next()[1]
            args = self.args()
            if cls == "RGBA":
                n = [self.number(a) for a in args]
                return ("color", (int(n[0]), int(n[1]), int(n[2]), round(n[3], 3) if len(n) > 3 else 1))
            assert cls == "Color", cls
            return args[0]
        if v == "Color":
            self.expect(".")
            name = self.next()[1]
            if name == "fromHex":
                return ("color", parse_hex(self.args()[0][1]))
            return ("color", NAMED[name])
        if v == "ColorTransformType":
            self.expect(".")
            return ("op", self.next()[1])
        if v == "nls":
            self.expect(".")
            self.expect("localize")
            args = self.args()
            assert len(args) == 2, args
            return args[1]
        if self.peek() == "(":
            return ("call", v, self.args())
        if v in self.colors and self.colors[v][0] in ("num", "color", "str"):
            return self.colors[v]
        return ("ref", v)

    def array(self):
        self.expect("[")
        out = []
        while self.peek() != "]":
            out.append(self.expr())
            if self.peek() == ",":
                self.next()
        self.expect("]")
        return ("list", out)


def num(n):
    return repr(int(n)) if n == int(n) else repr(n)


def color(c):
    return "base.Color{rgba = {%s}}" % ", ".join(num(x) for x in c)


def emit(v):
    k = v[0]
    if k == "null":
        return "nil"
    if k == "str":
        return json.dumps(v[1], ensure_ascii=False)
    if k == "num":
        return num(v[1])
    if k == "ref":
        return const(v[1])
    if k == "color":
        return color(v[1])
    if k == "call":
        assert v[1] in CALLS, v[1]
        return "color_value_%s(%s)" % (snake(v[1]).lower(), ", ".join(emit(a) for a in v[2]))
    if k == "obj":
        d = v[1]
        assert set(d) == {"dark", "light", "hcDark", "hcLight"}, d
        names = [("Dark", "dark"), ("Light", "light"), ("High_Contrast_Dark", "hcDark"), ("High_Contrast_Light", "hcLight")]
        return "Color_Defaults{%s}" % ", ".join(f".{o} = {emit(d[t])}" for o, t in names)
    raise AssertionError(v)


consts, regs, ids, known = [], [], {}, {}
for name in FILES:
    text = (folder / f"{name}Colors.ts").read_text()
    text = re.sub(r"^import .*?;$", "", text, flags=re.M | re.S)
    toks = tokens(text)
    p = Parser(toks, known)
    consts.append(f"\n// {name}Colors.ts")
    regs.append(f"\n\t// {name}Colors.ts")
    while p.i < len(toks):
        exported = p.peek() == "export"
        if exported:
            p.next()
        p.expect("const")
        var = p.next()[1]
        if p.peek() == ":":
            while p.peek() != "=":
                p.next()
        p.expect("=")
        v = p.expr()
        p.expect(";")
        if v[0] == "call" and v[1] == "registerColor":
            args = v[2]
            cid = args[0][1]
            assert cid not in ids, cid
            ids[cid] = var
            consts.append(f"{const(var)} :: {json.dumps(cid)}")
            extra = ""
            if len(args) > 3 and args[3] not in (("bool", False), ("null",)):
                assert args[3] == ("bool", True), args[3]
                extra += ", needs_transparency = true"
            if len(args) > 4:
                extra += ", deprecation_message = " + emit(args[4])
            assert args[2][0] == "str", args[2]
            regs.append(f"\tregister_color({const(var)}, {emit(args[1])}, {emit(args[2])}{extra})")
        else:
            known[var] = v
            if exported:
                assert v[0] == "color", (var, v)
                consts.append(f"{const(var)} :: {color(v[1])}")

names = [l.split(" ::")[0] for l in consts if " ::" in l]
assert len(names) == len(set(names)), [n for n in names if names.count(n) > 1]
out = ["// Ported from vscode/src/vs/platform/theme/common/colors/*.ts (MIT)",
       "// Generated by scripts/gen/gen_platform_colors.py; do not edit.", "package platform", "", 'import "hc:base"', "",
       "// Colour identifiers, named after the exported constants upstream."] + consts + [
       "", "@(private)", "register_all_default_colors :: proc() {"] + regs + ["}", ""]
(root / "src/platform/color_registry_data.odin").write_text("\n".join(out))
print(len(ids), "colors")

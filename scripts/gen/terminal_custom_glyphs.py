#!/usr/bin/env python3
"""Writes src/terminal_ui/custom_glyphs_data.odin from the glyph definitions of xterm.js.

Run: python3 -I scripts/gen/terminal_custom_glyphs.py

The definitions are an object literal in TypeScript. This script parses that literal; it runs nothing from it.
Path functions depend on xp and yp, so their coordinates become linear terms: ".5-x", ".5+3.3333y".
"""
import os
import re

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SOURCE = os.path.join(ROOT, "upstream/xterm.js/addons/addon-webgl/src/customGlyphs/CustomGlyphDefinitions.ts")
TARGET = os.path.join(ROOT, "src/terminal_ui/custom_glyphs_data.odin")

TOKEN = re.compile(
    r"\s+|//[^\n]*|/\*.*?\*/|(?P<string>'(?:\\.|[^'\\])*')|(?P<template>`[^`]*`)"
    r"|(?P<number>0b[01]+|0x[0-9A-Fa-f]+|\d*\.?\d+)|(?P<name>[A-Za-z_][\w.]*)|(?P<op>=>|\.\.\.|[{}\[\](),:+\-*/;])",
    re.S,
)


class Linear:
    """value + x * xp + y * yp"""

    def __init__(self, value=0.0, x=0.0, y=0.0):
        self.value, self.x, self.y = value, x, y

    def add(self, o, sign=1):
        return Linear(self.value + sign * o.value, self.x + sign * o.x, self.y + sign * o.y)

    def scale(self, k):
        return Linear(self.value * k, self.x * k, self.y * k)

    def text(self):
        out = number(self.value)
        for k, name in ((self.x, "x"), (self.y, "y")):
            if abs(k) > 1e-9:
                out += ("-" if k < 0 else "+") + ("" if abs(abs(k) - 1) < 1e-9 else number(abs(k))) + name
        return out


def number(v):
    text = f"{v:.6f}".rstrip("0").rstrip(".")
    return "0" if text in ("-0", "") else re.sub(r"^(-?)0\.", r"\1.", text)


def tokenize(text):
    at, out = 0, []
    while at < len(text):
        m = TOKEN.match(text, at)
        if not m:
            raise SyntaxError(text[at:at + 60])
        if m.lastgroup:
            out.append((m.lastgroup, m.group()))
        at = m.end()
    return out


def unquote(s):
    s = re.sub(r"\\u\{([0-9A-Fa-f]+)\}", lambda m: chr(int(m.group(1), 16)), s[1:-1])
    return re.sub(r"\\u([0-9A-Fa-f]{4})", lambda m: chr(int(m.group(1), 16)), s)


class Parser:
    def __init__(self, text, names):
        self.tokens, self.at, self.names = tokenize(text), 0, names

    def peek(self):
        return self.tokens[self.at] if self.at < len(self.tokens) else ("end", "")

    def take(self, op=None):
        t = self.peek()
        if op is not None and t[1] != op:
            raise SyntaxError(f"expected {op}, got {t}")
        self.at += 1
        return t

    def template(self, text):
        return re.sub(r"\$\{([^}]*)\}", lambda m: self.inner(m.group(1)), text[1:-1])

    def inner(self, text):
        v = Parser(text, self.names).expression()
        return v if isinstance(v, str) else v.text()

    def expression(self):
        left = self.term()
        while self.peek()[1] in ("+", "-"):
            sign = 1 if self.take()[1] == "+" else -1
            left = left.add(self.term(), sign)
        return left

    def term(self):
        left = self.value()
        while self.peek()[1] in ("*", "/"):
            op, right = self.take()[1], self.value()
            assert right.x == 0 and right.y == 0
            left = left.scale(right.value if op == "*" else 1 / right.value)
        return left

    def value(self):
        kind, text = self.take()
        if kind == "string":
            return unquote(text)
        if kind == "template":
            return self.template(text)
        if kind == "number":
            return Linear(float(int(text, 0)) if text[:2] in ("0b", "0x") else float(text))
        if kind == "name":
            if self.peek()[1] == "(":
                self.take("(")
                arg = self.expression()
                self.take(")")
                return self.names[text](arg)
            if text == "xp":
                return Linear(0, 1, 0)
            if text == "yp":
                return Linear(0, 0, 1)
            if text.startswith("CustomGlyph"):
                return text.split(".")[1]
            return self.names[text]
        if text == "-":
            return self.value().scale(-1)
        if text == "(":
            rest = self.tokens[self.at:self.at + 9]
            arrow = next((i for i, t in enumerate(rest) if t[1] == "=>"), None)
            if arrow is not None and all(t[1] in ("xp", "yp", "number", ",", ":", ")") for t in rest[:arrow]):
                self.at += arrow + 1
                return self.expression()
            v = self.expression()
            self.take(")")
            return v
        if text == "[":
            out = []
            while self.peek()[1] != "]":
                out.append(self.expression())
                if self.peek()[1] == ",":
                    self.take()
            self.take("]")
            return out
        if text == "{":
            out = {}
            while self.peek()[1] != "}":
                key = self.take()
                if key[1] == "...":  # the braille patterns, which need no table
                    depth = 0
                    while not (depth == 0 and self.peek()[1] in (",", "}")):
                        depth += {"(": 1, "[": 1, "{": 1, ")": -1, "]": -1, "}": -1}.get(self.take()[1], 0)
                else:
                    self.take(":")
                    out[unquote(key[1]) if key[0] == "string" else key[1]] = self.expression()
                if self.peek()[1] == ",":
                    self.take()
            self.take("}")
            return out
        raise SyntaxError(f"unexpected {kind} {text}")


def sextant(pattern):
    bits, rows, path = int(pattern.value), ((0, .375), (.375, .625), (.625, 1)), []
    for row, (top, bottom) in enumerate(rows):
        left, right = bits >> row * 2 & 1, bits >> row * 2 + 1 & 1
        if left or right:
            a, b = 0 if left else .5, 1 if right else .5
            path.append(" ".join(f"{c}{number(x)},{number(y)}" for c, x, y in (("M", a, top), ("L", b, top), ("L", b, bottom), ("L", a, bottom))) + " Z")
    return {"type": "PATH_FUNCTION", "data": " ".join(path)}


def segmented_digit(pattern):
    bits, path = int(pattern.value), []
    seg_w, seg_h, pad_x, pad_y, gap = .15, .075, .05, .175, .015
    left, right, top, bottom, mid = pad_x, 1 - pad_x, pad_y, 1 - pad_y, .5

    def polygon(points):
        path.append(" ".join(("L" if i else "M") + f"{number(x)},{number(y)}" for i, (x, y) in enumerate(points)) + " Z")

    def horizontal(y):
        x1, x2, t = left + seg_w + gap, right - seg_w - gap, seg_w / 2
        polygon(((x1, y + seg_h / 2), (x1 + t, y), (x2 - t, y), (x2, y + seg_h / 2), (x2 - t, y + seg_h), (x1 + t, y + seg_h)))

    def vertical(x, y1, y2):
        t = seg_h / 2
        polygon(((x + seg_w / 2, y1), (x + seg_w, y1 + t), (x + seg_w, y2 - t), (x + seg_w / 2, y2), (x, y2 - t), (x, y1 + t)))

    upper, lower = (top + seg_h + gap, mid - gap), (mid + gap, bottom - seg_h - gap)
    if bits & 0b1000000: horizontal(top)
    if bits & 0b0100000: vertical(right - seg_w, *upper)
    if bits & 0b0010000: vertical(right - seg_w, *lower)
    if bits & 0b0001000: horizontal(bottom - seg_h)
    if bits & 0b0000100: vertical(left, *lower)
    if bits & 0b0000010: vertical(left, *upper)
    if bits & 0b0000001: horizontal(mid - seg_h / 2)
    return " ".join(path)


def part_text(part):
    kind, data = part["type"], part["data"]
    fields = []
    if kind == "SOLID_OCTANT_BLOCK_VECTOR":
        blocks = "".join("".join(str(int(b[k].value)) for k in "xywh") for b in data)
        fields += ["kind = .Blocks", f'path = "{blocks}"']
    elif kind == "BLOCK_PATTERN":
        bits = sum(int(data[y][x].value) << y * 2 + x for y in range(2) for x in range(2))
        fields += ["kind = .Pattern", f"pattern = {bits}"]
    elif kind in ("PATH", "PATH_FUNCTION"):
        fields += ["kind = .Path" if kind == "PATH" else "kind = .Line_Path", f'path = "{data}"']
        if "strokeWidth" in part:
            fields.append(f"stroke = {int(part['strokeWidth'].value)}")
    elif kind in ("VECTOR_SHAPE", "PATH_NEGATIVE"):
        fields += ["kind = .Shape" if kind == "VECTOR_SHAPE" else "kind = .Negative", f'path = "{data["d"]}"']
        if data["type"] == "STROKE":
            fields.append("stroke = 1")
        for key, name in (("leftPadding", "left_padding"), ("rightPadding", "right_padding")):
            if key in data:
                fields.append(f"{name} = {int(data[key].value)}")
    else:
        raise ValueError(kind)
    if part.get("scaleType") == "CHAR":
        fields.append("fits_character = true")
    if "clipPath" in part:
        fields.append(f'clip = "{part["clipPath"]}"')
    return "{" + ", ".join(fields) + "}"


def main():
    source = open(SOURCE, encoding="utf-8").read()
    names = {"sextant": sextant, "segmentedDigit": segmented_digit}
    for m in re.finditer(r"\*/\s*(\w+) = ('[^']*')", source):
        names["Shapes." + m.group(1)] = unquote(m.group(2))
    for m in re.finditer(r"export const (\w+): CustomGlyphDefinitionPart = Object\.freeze\((.*)\);", source):
        names["GitBranchSymbolsParts." + m.group(1)] = Parser(m.group(2), names).expression()
    start = source.index("{", source.index("= {", source.index("export const customGlyphDefinitions")))
    table = Parser(source[start:source.index("\n};", start) + 2], names).expression()

    parts, glyphs = [], []
    for char, definition in table.items():
        definition = definition if isinstance(definition, list) else [definition]
        glyphs.append((ord(char), len(parts), len(definition)))
        parts += [part_text(p) for p in definition]
    glyphs.sort()
    with open(TARGET, "w", encoding="utf-8") as f:
        f.write("// Ported from xterm.js/addons/addon-webgl/src/customGlyphs/CustomGlyphDefinitions.ts (MIT)\n")
        f.write("// Generated by scripts/gen/terminal_custom_glyphs.py. Do not edit.\npackage terminal_ui\n\n")
        f.write("// Sorted by code point. Braille patterns are computed instead.\n@(private, rodata)\nCUSTOM_GLYPHS := [?]Custom_Glyph {\n")
        f.writelines(f"\t{{0x{c:x}, {first}, {count}}},\n" for c, first, count in glyphs)
        f.write("}\n\n@(private, rodata)\nCUSTOM_GLYPH_PARTS := [?]Glyph_Part {\n")
        f.writelines(f"\t{p},\n" for p in parts)
        f.write("}\n")
    print(len(glyphs), "glyphs,", len(parts), "parts")


main()

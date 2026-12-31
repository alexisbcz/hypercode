#!/usr/bin/env python3
"""Generates src/regex/unicode_data.odin: \\p{...} ranges and names, case-insensitive orbits and full case mapping.

General_Category, Script and most binary properties come from upstream/oniguruma/src/unicode_property_data.c, with the
exact spelling of the names from upstream/oniguruma/doc/UNICODE_PROPERTIES (ECMAScript names are case sensitive).
Case mapping, Bidi_Mirrored and Changes_When_NFKC_Casefolded come from Python's own Unicode database.

Run: python3 -I scripts/gen/regex_unicode_data.py
"""
import pathlib
import re
import sys
import unicodedata

ROOT = pathlib.Path(__file__).resolve().parents[2]
ONIG = (ROOT / "upstream/oniguruma/src/unicode_property_data.c").read_text("utf-8")
NAMES = (ROOT / "upstream/oniguruma/doc/UNICODE_PROPERTIES").read_text("utf-8").split("\n")
OUT = ROOT / "src/regex/unicode_data.odin"
ALL = [c for c in range(0x110000) if not 0xD800 <= c <= 0xDFFF]

GC = {
    "LC": ["Cased_Letter"], "Pe": ["Close_Punctuation"], "Pc": ["Connector_Punctuation"], "Cc": ["Control", "cntrl"],
    "Sc": ["Currency_Symbol"], "Pd": ["Dash_Punctuation"], "Nd": ["Decimal_Number", "digit"], "Me": ["Enclosing_Mark"],
    "Pf": ["Final_Punctuation"], "Cf": ["Format"], "Pi": ["Initial_Punctuation"], "L": ["Letter"],
    "Nl": ["Letter_Number"], "Zl": ["Line_Separator"], "Ll": ["Lowercase_Letter"], "M": ["Mark", "Combining_Mark"],
    "Sm": ["Math_Symbol"], "Lm": ["Modifier_Letter"], "Sk": ["Modifier_Symbol"], "Mn": ["Nonspacing_Mark"],
    "N": ["Number"], "Ps": ["Open_Punctuation"], "C": ["Other"], "Lo": ["Other_Letter"], "No": ["Other_Number"],
    "Po": ["Other_Punctuation"], "So": ["Other_Symbol"], "Zp": ["Paragraph_Separator"], "Co": ["Private_Use"],
    "P": ["Punctuation", "punct"], "Z": ["Separator"], "Zs": ["Space_Separator"], "Mc": ["Spacing_Mark"],
    "Cs": ["Surrogate"], "S": ["Symbol"], "Lt": ["Titlecase_Letter"], "Cn": ["Unassigned"], "Lu": ["Uppercase_Letter"],
}
# The table "Binary Unicode property aliases" of ECMA-262, minus the two computed below.
BINARY = {
    "ASCII": [], "ASCII_Hex_Digit": ["AHex"], "Alphabetic": ["Alpha"], "Any": [], "Assigned": [],
    "Bidi_Control": ["Bidi_C"], "Case_Ignorable": ["CI"], "Cased": [], "Changes_When_Casefolded": ["CWCF"],
    "Changes_When_Casemapped": ["CWCM"], "Changes_When_Lowercased": ["CWL"], "Changes_When_Titlecased": ["CWT"],
    "Changes_When_Uppercased": ["CWU"], "Dash": [], "Default_Ignorable_Code_Point": ["DI"], "Deprecated": ["Dep"],
    "Diacritic": ["Dia"], "Emoji": [], "Emoji_Component": ["EComp"], "Emoji_Modifier": ["EMod"],
    "Emoji_Modifier_Base": ["EBase"], "Emoji_Presentation": ["EPres"], "Extended_Pictographic": ["ExtPict"],
    "Extender": ["Ext"], "Grapheme_Base": ["Gr_Base"], "Grapheme_Extend": ["Gr_Ext"], "Hex_Digit": ["Hex"],
    "IDS_Binary_Operator": ["IDSB"], "IDS_Trinary_Operator": ["IDST"], "ID_Continue": ["IDC"], "ID_Start": ["IDS"],
    "Ideographic": ["Ideo"], "Join_Control": ["Join_C"], "Logical_Order_Exception": ["LOE"], "Lowercase": ["Lower"],
    "Math": [], "Noncharacter_Code_Point": ["NChar"], "Pattern_Syntax": ["Pat_Syn"],
    "Pattern_White_Space": ["Pat_WS"], "Quotation_Mark": ["QMark"], "Radical": [], "Regional_Indicator": ["RI"],
    "Sentence_Terminal": ["STerm"], "Soft_Dotted": ["SD"], "Terminal_Punctuation": ["Term"],
    "Unified_Ideograph": ["UIdeo"], "Uppercase": ["Upper"], "Variation_Selector": ["VS"],
    "White_Space": ["space"], "XID_Continue": ["XIDC"], "XID_Start": ["XIDS"],
}

o = []


def table(name, elem, rows, per_line):
    o.append("@(private, rodata)")
    o.append(f"{name} := [{len(rows)}]{elem}{{")
    for i in range(0, len(rows), per_line):
        o.append("\t" + ", ".join(rows[i:i + per_line]) + ",")
    o.append("}")
    o.append("")


def tup(*xs):
    return "{" + ", ".join(str(x) for x in xs) + "}"


def norm(s):
    return re.sub(r"[ _-]", "", s).lower()


def to_ranges(cps):
    out = []
    for c in cps:
        if out and out[-1][1] + 1 == c:
            out[-1][1] = c
        else:
            out.append([c, c])
    return out


# Oniguruma's tables, by C identifier.
raw, prop_ident, prop_kind = {}, {}, {}
for m in re.finditer(r"(CR_\w+)\[\] = \{ (\d+),(.*?)\};", ONIG, re.S):
    nums = [int(x, 16) for x in re.findall(r"0x[0-9a-fA-F]+", m.group(3))]
    assert len(nums) == 2 * int(m.group(2)), m.group(1)
    raw[m.group(1)] = [nums[i:i + 2] for i in range(0, len(nums), 2)]
for m in re.finditer(r"#define (CR_\w+) (CR_\w+)", ONIG):
    raw[m.group(1)] = m.group(2)
for m in re.finditer(r"/\* PROPERTY: '([^']+)': (.*?) \*/", ONIG):
    prop_kind["CR_" + m.group(1)] = m.group(2)


def resolve(ident):
    while isinstance(raw[ident], str):
        ident = raw[ident]
    return raw[ident]


order = re.findall(r"CR_\w+", re.search(r"CodeRanges\[\] = \{(.*?)\};", ONIG, re.S).group(1))
index = {m.group(1).lower(): int(m.group(2)) for m in re.finditer(r"#define PROP_INDEX_(\w+) (\d+)", ONIG)}

flat, slices = [], {}
entries = []  # (kind, name, start, count)


def add(kind, names, rows):
    key = tuple(map(tuple, rows))
    if key not in slices:
        slices[key] = (len(flat), len(rows))
        flat.extend(rows)
    for n in names:
        entries.append((kind, n, *slices[key]))


for short, longs in GC.items():
    add("General_Category", [short] + longs, resolve("CR_" + short))
scripts = {}
for name in NAMES:
    name = name.strip()
    i = index.get(norm(name))
    if i is not None and prop_kind.get(order[i]) == "Script":
        scripts.setdefault(i, []).append(name)
for i, names in scripts.items():
    assert 1 <= len(names) <= 3, names
    add("Script", names, resolve(order[i]))
for name, aliases in BINARY.items():
    add("Binary", [name] + aliases, resolve("CR_" + name))

assigned = set()
for a, b in resolve("CR_Assigned"):
    assigned.update(range(a, b + 1))
ignorable = set()
for a, b in resolve("CR_Default_Ignorable_Code_Point"):
    ignorable.update(range(a, b + 1))


def nfkc_casefold(s):
    while True:
        t = unicodedata.normalize("NFKC", "".join(c for c in s.casefold() if ord(c) not in ignorable))
        if t == s:
            return t
        s = t


add("Binary", ["Bidi_Mirrored", "Bidi_M"], to_ranges(c for c in ALL if c in assigned and unicodedata.mirrored(chr(c))))
add("Binary", ["Changes_When_NFKC_Casefolded", "CWKCF"],
    to_ranges(c for c in ALL if (c in assigned or c in ignorable) and nfkc_casefold(chr(c)) != chr(c)))


# Case-insensitive equivalence classes, as cycles: each row is {code point, next member of its class}.
def orbits(canon, cps):
    classes = {}
    for c in cps:
        classes.setdefault(canon(c), []).append(c)
    rows = []
    for members in classes.values():
        if len(members) > 1:
            rows += [(m, members[(i + 1) % len(members)]) for i, m in enumerate(members)]
    return [tup(*r) for r in sorted(rows)]


def legacy(c):  # Canonicalize without the u or v flag
    up = chr(c).upper()
    if len(up) != 1 or ord(up) > 0xFFFF or (c >= 128 and ord(up) < 128):
        return c
    return ord(up)


EXTRA = {0x1FD3: 0x0390, 0x1FE3: 0x03B0, 0xFB05: 0xFB06}  # S entries whose full folding is longer than one code point


def simple_fold(c):
    f = chr(c).casefold()
    if len(f) == 1:
        return ord(f)
    low = chr(c).lower()
    return EXTRA.get(c, ord(low) if len(low) == 1 else c)


o.append("// Generated by scripts/gen/regex_unicode_data.py. Do not edit.")
version = re.search(r"UNICODE_PROPERTY_VERSION\s+(\d\d)", ONIG).group(1)
o.append(f"// Properties: Unicode {version}, ported from oniguruma/src/unicode_property_data.c (BSD-2-Clause).")
o.append(f"// Case mapping: Unicode {unicodedata.unidata_version} (Python {sys.version.split()[0]}).")
o.append("package hc_regex")
o.append("")
o.append("// Members of one case-insensitive class form a cycle: {unit, next member}. Without the u and v flags.")
table("LEGACY_ORBITS", "[2]u16", orbits(legacy, [c for c in ALL if c < 0x10000]), 12)
o.append("// The same for simple case folding, used with the u and v flags.")
table("FOLD_ORBITS", "[2]u32", orbits(simple_fold, ALL), 12)
for name, fn in (("LOWER", str.lower), ("UPPER", str.upper)):
    single, multi = [], []
    for c in ALL:
        m = [ord(x) for x in fn(chr(c))]
        if m == [c]:
            continue
        if len(m) == 1:
            single.append(tup(c, m[0]))
        else:
            assert len(m) <= 3 and max(m) < 0x10000
            multi.append(tup(c, *(m + [0] * (3 - len(m)))))
    table(f"{name}_SINGLE", "[2]u32", single, 12)
    table(f"{name}_MULTI", "[4]u32", multi, 10)
table("PROPERTY_RANGES", "[2]u32", [tup(*r) for r in flat], 12)
assert len(flat) < 65536
o.append("@(private)")
o.append("Property_Kind :: enum u8 {General_Category, Script, Binary}")
o.append("")
o.append("// [start, start+count) indexes PROPERTY_RANGES.")
o.append("@(private)")
o.append("Property :: struct {name: string, kind: Property_Kind, start, count: u16}")
o.append("")
table("PROPERTIES", "Property", [f'{{"{n}", .{k}, {s}, {c}}}' for k, n, s, c in entries], 4)
while o[-1] == "":
    o.pop()
OUT.write_text("\n".join(o) + "\n", "utf-8")
print(OUT, "ranges", len(flat), "names", len(entries), "scripts", len(scripts))

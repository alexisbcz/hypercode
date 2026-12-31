#!/usr/bin/env python3
"""Generate the data of src/icons from upstream/pierre-icons and upstream/pierre-vscode-icons.
Run: python3 -I scripts/gen/icons_tables.py

assets/icons/icons.bin holds the shapes, src/icons/tables_data.odin the index and the file-icon theme.

Layout of one icon in icons.bin (little endian): u8 number of paths, then per path
  u8 flags (1 even-odd, 2 foreground layer, 4 background layer, 8 gradient), u8 opacity in 1/100, u16 size of the commands,
  with flag 8: 4 x i16 gradient line, then the commands: u8 letter and its operands.
Coordinates are absolute i16 in 1/1000 of a view box unit. Letters: M L H V C Q Z with the operands of SVG, and
A = rx, ry (u16 in 1/500), rotation in 1/10 degree (i16), u8 flags (1 large arc, 2 sweep), x, y.
"""
import json
import pathlib
import re
import struct
import xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parents[2]
ICONS = ROOT / 'upstream/pierre-icons'
FILE_ICONS = ROOT / 'upstream/pierre-vscode-icons'
BLOB = ROOT / 'assets/icons/icons.bin'
OUT = ROOT / 'src/icons/tables_data.odin'

# ---------------------------------------------------------------------------------------------------------------------
# SVG to commands

NUMBER = re.compile(r'[\s,]*([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)')
FLAG = re.compile(r'[\s,]*([01])')
OPERANDS = {'M': 2, 'L': 2, 'H': 1, 'V': 1, 'C': 6, 'S': 4, 'Q': 4, 'T': 2, 'A': 7, 'Z': 0}


def parse_path(d):
    """Yield absolute commands; S becomes C and T becomes Q."""
    pos, command = 0, None
    x = y = start_x = start_y = 0.0
    last_control = None  # of the previous C/S or Q/T, with its letter
    while True:
        while pos < len(d) and d[pos] in ' ,\t\r\n':
            pos += 1
        if pos >= len(d):
            return
        if d[pos].isalpha():
            command = d[pos]
            pos += 1
        elif command in 'Zz':
            raise ValueError(d)
        kind, relative = command.upper(), command.islower()
        v = []
        for i in range(OPERANDS[kind]):
            m = (FLAG if kind == 'A' and i in (3, 4) else NUMBER).match(d, pos)
            v.append(float(m.group(1)))
            pos = m.end()
        if relative and kind == 'H':
            v[0] += x
        elif relative and kind == 'V':
            v[0] += y
        elif relative:
            for i in range(5 if kind == 'A' else 0, len(v)):
                v[i] += x if (i - (5 if kind == 'A' else 0)) % 2 == 0 else y
        control = None
        if kind == 'S':
            c = last_control[1] if last_control and last_control[0] == 'C' else (x, y)
            kind, v = 'C', [2 * x - c[0], 2 * y - c[1]] + v
        elif kind == 'T':
            c = last_control[1] if last_control and last_control[0] == 'Q' else (x, y)
            kind, v = 'Q', [2 * x - c[0], 2 * y - c[1]] + v
        if kind in 'CQ':
            control = (kind, tuple(v[-4:-2]))
        yield kind, v
        last_control = control
        if kind == 'Z':
            x, y = start_x, start_y
        elif kind == 'H':
            x = v[0]
        elif kind == 'V':
            y = v[0]
        else:
            x, y = v[-2:]
        if kind == 'M':
            start_x, start_y = x, y
            command = 'l' if relative else 'L'


def fixed(value, scale=1000):
    n = int(value * scale + (0.5 if value >= 0 else -0.5))
    assert -32768 <= n <= 32767, value
    return struct.pack('<h', n)


def encode(commands, dx, dy):
    out = bytearray()
    for kind, v in commands:
        out += kind.encode()
        if kind == 'A':
            out += struct.pack('<HH', round(abs(v[0]) * 500), round(abs(v[1]) * 500)) + fixed(v[2], 10) + bytes([int(v[3]) | int(v[4]) << 1])
            v = v[5:]
        if kind == 'H':
            out += fixed(v[0] + dx)
        elif kind == 'V':
            out += fixed(v[0] + dy)
        else:
            for i in range(0, len(v), 2):
                out += fixed(v[i] + dx) + fixed(v[i + 1] + dy)
    return bytes(out)


def shape_commands(tag, e):
    get = lambda name: float(e.get(name, 0))
    if tag == 'path':
        return list(parse_path(e.get('d')))
    if tag == 'circle':
        x, y, r = get('cx'), get('cy'), get('r')
        return [('M', [x + r, y]), ('A', [r, r, 0, 0, 1, x - r, y]), ('A', [r, r, 0, 0, 1, x + r, y]), ('Z', [])]
    assert tag == 'rect' and e.get('ry') is None, tag
    x, y, w, h = get('x'), get('y'), get('width'), get('height')
    r = min(get('rx'), w / 2, h / 2)
    corner = lambda px, py: ('A', [r, r, 0, 0, 1, px, py])
    return [('M', [x + r, y]), ('H', [x + w - r]), corner(x + w, y + r), ('V', [y + h - r]), corner(x + w - r, y + h),
            ('H', [x + r]), corner(x, y + h - r), ('V', [y + r]), corner(x + r, y), ('Z', [])]


KNOWN = {'d', 'fill', 'fill-rule', 'clip-rule', 'clip-path', 'opacity', 'class', 'transform', 'cx', 'cy', 'r', 'x', 'y',
         'width', 'height', 'rx', 'stroke', 'stroke-width', 'stroke-linecap', 'stroke-linejoin'}


def convert(path):
    """Return (width, height, bytes) of one SVG file."""
    root = ET.parse(path).getroot()
    x0, y0, width, height = map(float, root.get('viewBox').split())
    assert (x0, y0, root.get('fill')) == (0, 0, 'none') and width == int(width) and height == int(height), path
    ids = {e.get('id'): e for e in root.iter() if e.get('id')}
    paths = []

    def visit(e, opacity, dx, dy):
        tag = e.tag.split('}')[1]
        if tag == 'defs':
            return
        if tag != 'svg':
            assert set(e.attrib) <= KNOWN, (path, e.attrib)
            opacity *= float(e.get('opacity', 1))
        if e.get('transform'):
            m = re.fullmatch(r'translate\(([-\d.]+) ([-\d.]+)\)', e.get('transform'))
            dx, dy = dx + float(m.group(1)), dy + float(m.group(2))
        if tag in ('svg', 'g'):
            for child in e:
                visit(child, opacity, dx, dy)
            return
        if e.get('clip-path'):
            # Every clip path of the collection is the view box itself.
            clip = list(ids[e.get('clip-path')[5:-1]])
            assert len(clip) == 1 and clip[0].get('d') == f'M0 0H{width:g}V{height:g}H0z', path
        if e.get('stroke'):
            # Only this icon has strokes, and it repeats their outlines as filled paths.
            assert path.name == 'IconReplaceAll.svg' and e.get('fill') is None, path
            return
        flags = 1 if e.get('fill-rule') == 'evenodd' else 0
        classes = (e.get('class') or '').split()
        flags |= 2 if 'fg' in classes else 4 if 'bg' in classes else 0
        gradient = b''
        fill = e.get('fill')
        if fill.startswith('url('):
            g = ids[fill[5:-1]]
            stops = [s.attrib for s in g]
            assert stops == [{'stop-color': 'currentColor'}, {'offset': '1', 'stop-color': 'currentColor', 'stop-opacity': '0'}]
            assert g.get('gradientUnits') == 'userSpaceOnUse'
            flags |= 8
            gradient = b''.join(fixed(float(g.get(k))) for k in ('x1', 'y1', 'x2', 'y2'))
        else:
            assert fill in ('black', 'currentColor'), (path, fill)
        commands = encode(shape_commands(tag, e), dx, dy)
        paths.append(struct.pack('<BBH', flags, round(opacity * 100), len(commands)) + gradient + commands)

    visit(root, 1.0, 0.0, 0.0)
    assert 0 < len(paths) < 256, path
    return int(width), int(height), bytes([len(paths)]) + b''.join(paths)


# ---------------------------------------------------------------------------------------------------------------------
# File-icon theme: a reader for the object literals in scripts/themes/*.mjs

TOKEN = re.compile(r"""\s+|//[^\n]*|(?P<str>"(?:[^"\\]|\\.)*")|(?P<num>\d*\.\d+|\d+)|(?P<id>[A-Za-z_]\w*)|(?P<op>\.\.\.|[{}\[\]().,:;=])""")


def read_module(path, scope):
    text = re.sub(r'^import .*?;$|^export function .*?^}$', '', path.read_text(), flags=re.S | re.M)
    tokens, pos = [], 0
    while pos < len(text):
        m = TOKEN.match(text, pos)
        assert m, text[pos:pos + 40]
        if m.lastgroup:
            tokens.append((m.lastgroup, m.group(m.lastgroup)))
        pos = m.end()
    i = 0

    def take(expected=None):
        nonlocal i
        i += 1
        assert expected is None or tokens[i - 1][1] == expected, (expected, tokens[i - 1])
        return tokens[i - 1]

    def values(end, read):
        out = []
        while tokens[i][1] != end:
            read(out)
            if tokens[i][1] == ',':
                take()
        take(end)
        return out

    def element(out):
        if tokens[i][1] == '...':
            take()
            out.extend(expression())
        else:
            out.append(expression())

    def prop(out):
        kind, key = take()
        take(':')
        out.append((json.loads(key) if kind == 'str' else key, expression()))

    def expression():
        kind, token = take()
        if token == '{':
            return dict(values('}', prop))
        if token == '[':
            return values(']', element)
        if kind == 'str':
            return json.loads(token)
        if kind == 'num':
            return float(token)
        value = scope[token]
        while tokens[i][1] in '.([':
            _, op = take()
            if op == '.':
                value = value[take()[1]]
            elif op == '[':
                value = value[take()[1]]
                take(']')
            else:
                value = value(*values(')', element))
        return value

    while i < len(tokens):
        if tokens[i][1] == 'export':
            take()
        if tokens[i][1] == 'default':
            take()
            scope['default'] = expression()
        else:
            take('const')
            name = take()[1]
            take('=')
            scope[name] = expression()
        take(';')
    return scope


palette_scope = read_module(FILE_ICONS / 'scripts/palette.mjs', {})
palette, fill = palette_scope['palette'], palette_scope['fill']
color = lambda hue: {'dark': hue['400'], 'light': hue['600']}
theme_scope = {'palette': palette, 'color': color, 'duoColor': lambda fg, bg: {'fg': color(fg), 'bg': color(bg)}}
parts = {name: read_module(FILE_ICONS / f'scripts/themes/{name}.mjs', dict(theme_scope))['default'] for name in ('minimal', 'default', 'complete')}
TIERS = {'minimal': parts['minimal'], 'default': parts['minimal'] + parts['default'],
         'complete': parts['minimal'] + parts['default'] + parts['complete']}

definitions = {}
for icon in TIERS['complete']:
    assert set(icon) <= {'name', 'svgName', 'color', 'opacity', 'fileExtensions', 'fileNames'}, icon
    definitions[icon['name']] = {**icon, 'svgName': icon.get('svgName', icon['name'])}
names = sorted(definitions)


def lookup(field):
    """key -> [index of the icon per tier, 255 if the tier has none]; VS Code compares names without case."""
    table = {}
    for t, icons in enumerate(TIERS.values()):
        for icon in icons:
            for key in icon.get(field, []):
                table.setdefault(key.lower(), [255] * 3)[t] = names.index(icon['name'])
    return sorted(table.items())


# ---------------------------------------------------------------------------------------------------------------------
# Write

blob = bytearray()
index = []


def add(name, path):
    width, height, data = convert(path)
    index.append((name, width, height, len(blob)))
    blob.extend(data)


for path in sorted((ICONS / 'svg').glob('*.svg')):
    add(path.stem, path)
for path in sorted((ICONS / 'beta/svg').glob('*/*.svg')):
    add(f'beta/{path.parent.name}/{path.stem.removesuffix("px")}', path)
for path in sorted((FILE_ICONS / 'svgs').glob('*.svg')):
    add(f'file/{path.stem}', path)
index.sort(key=lambda entry: entry[0].encode())
assert len({entry[0] for entry in index}) == len(index)

quote = lambda text: json.dumps(text, ensure_ascii=False)
rgb = lambda text: '0x' + text[1:].lower()

out = ['// Ported from pierre-icons/svg, pierre-icons/beta/svg and pierre-vscode-icons/{svgs,scripts/themes} (Apache-2.0)',
       '// Generated by scripts/gen/icons_tables.py, do not edit.', 'package icons', '',
       '@(private)', 'BLOB := #load("../../assets/icons/icons.bin")', '',
       '// Sorted by name.', '@(rodata)', f'ICONS := [{len(index)}]Icon {{']
out += [f'\t{{{quote(n)}, {w}, {h}, {offset}}},' for n, w, h, offset in index]
out += ['}', '', f'FILE_ICON_FILL := Icon_Color{{light = {rgb(fill["light"])}, dark = {rgb(fill["dark"])}}}', '',
        '// Sorted by name.', '@(rodata)', f'FILE_ICONS := [{len(names)}]File_Icon {{']
for name in names:
    d = definitions[name]
    fields = [f'name = {quote(name)}', f'icon = {quote("file/" + d["svgName"])}', f'opacity = {d.get("opacity", 1):g}']
    assert any(entry[0] == 'file/' + d['svgName'] for entry in index), name
    c = d.get('color')
    if c:
        pair = lambda p: f'{{{rgb(p["light"])}, {rgb(p["dark"])}}}'
        fields += ['has_color = true', f'fg = {pair(c.get("fg", c))}', f'bg = {pair(c.get("bg", c))}']
    out.append(f'\t{{{", ".join(fields)}}},')
out.append('}')
for title, field in (('FILE_EXTENSIONS', 'fileExtensions'), ('FILE_NAMES', 'fileNames')):
    table = lookup(field)
    out += ['', '// Lower case, sorted. Indexes into FILE_ICONS by set; 255 = not in the set.', '@(private, rodata)',
            f'{title} := [{len(table)}]File_Icon_Match {{']
    out += [f'\t{{{quote(key)}, {{{", ".join(map(str, value))}}}}},' for key, value in table]
    out.append('}')

BLOB.parent.mkdir(parents=True, exist_ok=True)
OUT.parent.mkdir(parents=True, exist_ok=True)
BLOB.write_bytes(blob)
OUT.write_text('\n'.join(out) + '\n')
print(len(index), 'icons,', len(blob), 'bytes,', len(names), 'file icons')

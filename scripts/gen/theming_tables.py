#!/usr/bin/env python3
"""Generate the data of src/theming from the Pierre packages in upstream/. Run: python3 -I scripts/gen/theming_tables.py

Writes assets/pierre_themes/*.json (copies of the built VS Code themes) and src/theming/tables_data.odin: the embedded themes,
the highlights token names, the palettes, the role sets and the theme template of createTheme.ts.
As a transcription check, the script evaluates its own tables and compares the result with the built sRGB themes.
"""
import json
import pathlib
import re
import shutil

ROOT = pathlib.Path(__file__).resolve().parents[2]
PIERRE = ROOT / 'upstream/pierre/packages'
THEME = PIERRE / 'theme'
ASSETS = ROOT / 'assets/pierre_themes'
OUT = ROOT / 'src/theming/tables_data.odin'

TOKEN = re.compile(r"""\s+|//[^\n]*|/\*.*?\*/|(?P<str>'(?:[^'\\]|\\.)*')|(?P<num>\d*\.\d+|\d+)|(?P<id>[A-Za-z_]\w*)|(?P<op>===|[-{}\[\]().,:?!])""", re.S)


class Parser:
    """A reader for the object literals in the theme sources; expressions become nested tuples."""

    def __init__(self, text, start):
        self.tokens = []
        pos = start
        while pos < len(text):
            m = TOKEN.match(text, pos)
            if not m:
                break  # e.g. `;`: the end of the literal
            if m.lastgroup:
                self.tokens.append((m.lastgroup, m.group(m.lastgroup)))
            pos = m.end()
        self.i = 0

    def peek(self):
        return self.tokens[self.i][1]

    def next(self):
        self.i += 1
        return self.tokens[self.i - 1]

    def accept(self, op):
        if self.i < len(self.tokens) and self.tokens[self.i] == ('op', op):
            self.i += 1
            return True
        return False

    def expect(self, op):
        assert self.accept(op), (op, self.tokens[self.i:self.i + 5])

    def items(self, end, item):
        out = []
        while not self.accept(end):
            out.append(item())
            if not self.accept(','):
                self.expect(end)
                break
        return out

    def prop(self):
        kind, key = self.next()
        key = key[1:-1] if kind == 'str' else key
        value = self.expr() if self.accept(':') else ('ref', key)
        return key, value

    def expr(self):
        kind, text = self.next()
        if text == '{':
            return dict(self.items('}', self.prop))
        if text == '[':
            return self.items(']', self.expr)
        if kind == 'str':
            return text[1:-1]
        if kind == 'num':
            return float(text)
        assert kind == 'id', (kind, text)
        value = ('ref', text)
        while True:
            if self.accept('.'):
                value = ('ref', value[1] + '.' + self.next()[1])
            elif self.accept('['):
                value = ('ref', value[1] + '.' + self.next()[1][1:-1])
                self.expect(']')
            elif self.accept('('):
                value = ('call', value[1], self.items(')', self.expr))
            elif self.accept('==='):
                assert value == ('ref', 'kind') and self.expr() == 'dark'
                self.expect('?')
                dark = self.expr()
                self.expect(':')
                value = ('by_type', self.expr(), dark)  # light, dark
            else:
                return value


def literal(path, marker):
    text = path.read_text()
    return Parser(text, text.index(marker) + len(marker)).expr()


def resolve(value, scope):
    if isinstance(value, dict):
        return {k: resolve(v, scope) for k, v in value.items()}
    if isinstance(value, tuple):
        current = scope
        for part in value[1].split('.'):
            current = current[part]
        return current
    return value


# ---------------------------------------------------------------------------------------------------------------------
# Read

source = (THEME / 'src/palettes.ts').read_text()
palettes = {name: literal(THEME / 'src/palettes.ts', f'const {name} = ') for name in re.findall(r'^const (\w+) = \{', source, re.M)}

ROLE_SETS = ['light', 'lightSoft', 'protanDeutanLight', 'tritanopiaLight', 'dark', 'darkSoft', 'protanDeutanDark', 'tritanopiaDark']
role_sets = {}
for name in ROLE_SETS:
    role_sets[name] = resolve(literal(THEME / f'src/roles/{name}.ts', f'export const {name}: Roles = '), {**palettes, **role_sets})

fields = []
for group, body in re.findall(r'(\w+): \{(.*?)\n?\s*\};', (THEME / 'src/roles/Roles.ts').read_text().split('=', 1)[1][3:], re.S):
    fields += [f'{group}.{field}' for field in re.findall(r'(\w+): string', body)]
assert len(fields) == sum(len(group) for group in role_sets['dark'].values())

template = Parser((THEME / 'src/createTheme.ts').read_text(), (THEME / 'src/createTheme.ts').read_text().index('return {\n    name,') + 7).expr()

# ---------------------------------------------------------------------------------------------------------------------
# Check the template against the built themes


def hex_mix(a, b, w):
    rgb = lambda c: [int(c[i:i + 2], 16) for i in (1, 3, 5)]
    return '#' + ''.join(f'{int(x * (1 - w) + y * w + 0.5):02x}' for x, y in zip(rgb(a), rgb(b)))


def evaluate(value, scope, kind):
    if isinstance(value, dict):
        return {k: evaluate(v, scope, kind) for k, v in value.items()}
    if isinstance(value, list):
        return [evaluate(v, scope, kind) for v in value]
    if isinstance(value, tuple) and value[0] == 'by_type':
        return value[2 if kind == 'dark' else 1]
    if isinstance(value, tuple) and value[0] == 'call':
        args = [evaluate(v, scope, kind) for v in value[2]]
        if value[1] == 'mix':
            return hex_mix(*args)
        assert value[1] == 'alpha'
        return args[0] + f'{int(args[1] * 255 + 0.5):02x}'
    return resolve(value, scope)


BUILT = {'light': '', 'lightSoft': '-soft', 'protanDeutanLight': '-protanopia-deuteranopia', 'tritanopiaLight': '-tritanopia',
         'dark': '', 'darkSoft': '-soft', 'protanDeutanDark': '-protanopia-deuteranopia', 'tritanopiaDark': '-tritanopia'}
for index, (name, suffix) in enumerate(BUILT.items()):
    kind = 'light' if index < 4 else 'dark'
    built = json.loads((THEME / f'themes/pierre-{kind}{suffix}.json').read_text())
    for part in ('colors', 'tokenColors', 'semanticTokenColors'):
        assert evaluate(template[part], {'c': role_sets[name]}, kind) == built[part], (name, part)

# ---------------------------------------------------------------------------------------------------------------------
# Write


def ada(name):
    return '_'.join(word[0].upper() + word[1:] for word in re.sub(r'(?<=[a-z0-9])(?=[A-Z])', '_', name.replace('.', '_')).split('_'))


def role(value):
    assert value[0] == 'ref' and value[1][2:] in fields, value
    return '.' + ada(value[1][2:])


def quote(text):
    return json.dumps(text, ensure_ascii=False)


def number(value):
    return f'{value:g}'


ASSETS.mkdir(parents=True, exist_ok=True)
names = [f'pierre-{kind}{suffix}' for kind in ('light', 'dark')
         for suffix in ('', '-soft', '-vibrant', '-protanopia-deuteranopia', '-tritanopia')]
assert sorted(names) == sorted(p.stem for p in (THEME / 'themes').glob('*.json'))
for name in names:
    shutil.copyfile(THEME / f'themes/{name}.json', ASSETS / f'{name}.json')

tokens = re.findall(r"^\s*'([^']+)',$", (PIERRE / 'highlights/lib/token-types.ts').read_text(), re.M)
assert tokens[0] == 'none' and tokens[-2:] == ['background', 'foreground']

out = ['// Ported from pierre/packages/theme/src (Apache-2.0)',
       '// Generated by scripts/gen/theming_tables.py, do not edit.', 'package theming', '',
       '// The built-in themes in display order, embedded in the binary.', '@(private)', 'PIERRE_THEMES := [?]Pierre_Theme {']
for name in names:
    display = json.loads((ASSETS / f'{name}.json').read_text())['displayName']
    out.append(f'\t{{{quote(name)}, {quote(display)}, .{name.split("-")[1].capitalize()}, #load("../../assets/pierre_themes/{name}.json", string)}},')
out += ['}', '', f'TOKEN_COUNT :: {len(tokens)}', '',
        '// Token names of the highlights package; the index is its token id.', '@(rodata)', 'TOKEN_TYPES := [TOKEN_COUNT]string {']
out += [f'\t{quote(t)},' for t in tokens]
out += ['}', '', '// The colors a theme is built from, see create_theme.', 'Role :: enum u8 {']
out += [f'\t{ada(f)},' for f in fields]
out += ['}', '', 'Palette_Color :: struct {', '\tpalette, stop, hex: string,', '}', '',
        '// `gray` is a reference scale for consumers; no built-in role set uses it.', '@(rodata)', 'PALETTES := [?]Palette_Color {']
out += [f'\t{{{quote(p)}, {quote(s)}, {quote(h)}}},' for p, stops in palettes.items() for s, h in stops.items()]
out += ['}', '']
for name in ROLE_SETS:
    out += ['@(rodata)', f'ROLES_{ada(name).upper()} := Roles {{']
    out += [f'\t.{ada(f)} = {quote(role_sets[name][f.split(".")[0]][f.split(".")[1]])},' for f in fields]
    out += ['}', '']

out += ['@(private, rodata)', 'COLOR_TEMPLATE := [?]Color_Template {']
for key, value in template['colors'].items():
    if value[0] == 'ref':
        out.append(f'\t{{id = {quote(key)}, role = {role(value)}}},')
        continue
    args = value[2]
    if value[1] == 'mix':
        out.append(f'\t{{id = {quote(key)}, op = .Mix, role = {role(args[0])}, other = {role(args[1])}, light = {number(args[2])}, dark = {number(args[2])}}},')
    else:
        light, dark = args[1][1:] if isinstance(args[1], tuple) else (args[1], args[1])
        out.append(f'\t{{id = {quote(key)}, op = .Alpha, role = {role(args[0])}, light = {number(light)}, dark = {number(dark)}}},')
out += ['}', '', '@(private)', 'TOKEN_TEMPLATE := [?]Token_Template {']
for rule in template['tokenColors']:
    scopes = rule['scope'] if isinstance(rule['scope'], list) else [rule['scope']]
    settings = rule['settings']
    assert set(settings) <= {'foreground', 'fontStyle'} and set(rule) == {'scope', 'settings'}
    parts = [f'scopes = {{{", ".join(quote(s) for s in scopes)}}}']
    if 'foreground' in settings:
        parts.append(f'role = Role{role(settings["foreground"])}')
    if 'fontStyle' in settings:
        parts.append(f'font_style = {quote(settings["fontStyle"])}')
    out.append(f'\t{{{", ".join(parts)}}},')
out += ['}', '', '@(private, rodata)', 'SEMANTIC_TEMPLATE := [?]Semantic_Template {']
out += [f'\t{{{quote(k)}, {role(v)}}},' for k, v in template['semanticTokenColors'].items()]
out += ['}']
OUT.parent.mkdir(parents=True, exist_ok=True)
OUT.write_text('\n'.join(out) + '\n')
print(len(names), 'themes,', len(tokens), 'tokens,', len(fields), 'roles,', len(template['colors']), 'colors,', len(template['tokenColors']), 'rules')

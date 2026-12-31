#!/usr/bin/env python3
"""Generate assets/editor/settings.json: the schema of every `editor.*` and `diffEditor.*` setting.
Run: python3 -I scripts/gen/editor_settings.py

Reads the schemas in upstream/vscode/src/vs/editor/common/config/{editorOptions,editorConfigurationSchema}.ts with a small
evaluator for the expressions they are written in. Output: an object from setting to its JSON schema plus the VS Code fields
scope, included, tags and restricted. A value that depends on the system is {"$os": {"darwin": .., "windows": .., "linux": ..}}.
"""
import json
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[2]
COMMON = ROOT / 'upstream/vscode/src/vs/editor/common'
OUT = ROOT / 'assets/editor/settings.json'

# Settings of things that Hypercode does not have: Monarch and TextMate tokenizers, tree-sitter, the web renderers, a choice of
# diff algorithms, and telemetry.
DROPPED = re.compile(
    r'editor\.(textMateWebAssembly|experimentalGpuAcceleration|(dirtyDiff|minimalEdits)\.useDiffPackage'
    r'|experimental\.(asyncTokenization|editorView|treeSitter|preferTreeSitter).*)'
    r'|diffEditor\.(diffAlgorithm|experimental\.(verifyDiffSampleRate|showMoves))')
IGNORED_FIELDS = {'experiment', 'agentsWindow'}

TOKEN = re.compile(r'''
    (?P<space>\s+|//[^\n]*|/\*.*?\*/)
  | (?P<number>0x[\da-fA-F]+|\d[\d_]*(?:\.\d+)?)
  | (?P<name>[A-Za-z_$][\w$]*)
  | (?P<string>'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*")
  | (?P<template>`(?:[^`\\]|\\.)*`)
  | (?P<punct>\.\.\.|=>|===|!==|\|\||&&|<<|[{}\[\]():;,.?<>=+\-*/|!&])''', re.S | re.X)
ESCAPES = {'n': '\n', 't': '\t', 'r': '\r', '\n': ''}


class Symbol(str):
    """A name whose value does not matter, like EditorOption.wordWrap."""


def tokenize(text):
    pos, out = 0, []
    while pos < len(text):
        m = TOKEN.match(text, pos)
        if not m:
            break  # a regular expression or something else outside of what is evaluated
        if m.lastgroup != 'space':
            out.append((m.lastgroup, m[0]))
        pos = m.end()
    return out


def unquote(s):
    def escape(m):
        return chr(int(m[2], 16)) if m[2] else ESCAPES.get(m[1], m[1])
    return re.sub(r'\\(u([\da-fA-F]{4})|.)', escape, s[1:-1], flags=re.S)


class Evaluator:
    def __init__(self, text, env):
        self.tokens, self.pos, self.env = tokenize(text), 0, env

    def peek(self, offset=0):
        i = self.pos + offset
        return self.tokens[i][1] if i < len(self.tokens) else ''

    def take(self, value):
        if self.peek() == value and self.tokens[self.pos][0] != 'string':
            self.pos += 1
            return True
        return False

    def expect(self, value):
        if not self.take(value):
            raise SyntaxError(f'expected {value!r} at {[t[1] for t in self.tokens[self.pos:self.pos + 12]]}')

    def expression(self):
        value = self.or_()
        if self.take('?'):
            a = self.expression()
            self.expect(':')
            b = self.expression()
            value = a if value else b
        while self.peek() in ('as', 'satisfies'):
            self.pos += 1
            self.type_()
        return value

    def type_(self):
        """Skips a type."""
        depth = 0
        while self.pos < len(self.tokens):
            t = self.peek()
            if depth == 0 and t in (',', ')', ']', '}', ';', '='):
                return
            depth += (t in '([{<') - (t in ')]}>')
            self.pos += 1

    def or_(self):
        value = self.sum()
        while self.take('||'):
            other = self.sum()
            value = value or other
        return value

    def sum(self):
        value = self.unary()
        while self.peek() == '+':
            self.pos += 1
            value += self.unary()
        return value

    def unary(self):
        if self.take('-'):
            return -self.unary()
        if self.take('<'):  # a cast
            self.type_()
            self.expect('>')
        value = self.primary()
        while True:
            if self.take('.'):
                name = self.peek()
                self.pos += 1
                if isinstance(value, dict):
                    value = value[name]
                elif isinstance(value, Symbol):
                    value = Symbol(f'{value}.{name}')
                    value = self.env.get(value, value)
                else:
                    raise TypeError(f'.{name} of {value!r}')
            elif self.peek() == '(' and isinstance(value, Symbol):
                value = self.call(value, self.arguments())
            else:
                return value

    def arguments(self):
        self.expect('(')
        out = []
        while not self.take(')'):
            out.append(self.expression())
            if not self.take(','):
                self.expect(')')
                break
        return out

    def call(self, name, args):
        if name == 'nls.localize':
            return re.sub(r'\{(\d+)\}', lambda m: str(args[2 + int(m[1])]), args[1]) if len(args) > 2 else args[1]
        if name == 'register':
            return args[0]
        raise NameError(f'call of {name}')

    def is_arrow(self):
        if self.peek(1) == '=>':
            return True
        if self.peek() != '(':
            return False
        depth, i = 0, 0
        while self.peek(i):
            depth += (self.peek(i) == '(') - (self.peek(i) == ')')
            i += 1
            if depth == 0:
                return self.peek(i) == '=>'
        return False

    def skip_function(self):
        depth = 0
        while True:
            t = self.peek()
            if depth == 0 and t in (',', ')'):
                return None
            depth += (t in '([{') - (t in ')]}')
            self.pos += 1

    def primary(self):
        kind, text = self.tokens[self.pos]
        if self.is_arrow():
            if text == '(':
                self.pos += 1
                while not self.take(')'):
                    self.pos += 1
            return self.skip_function()
        self.pos += 1
        if kind == 'string':
            return unquote(text)
        if kind == 'template':
            return re.sub(r'\$\{([\w.]+)\}', lambda m: str(Evaluator(m[1], self.env).expression()), unquote(text))
        if kind == 'number':
            text = text.replace('_', '')
            return float(text) if '.' in text else int(text, 0)
        if text == '!':
            return not self.unary()
        if text == '(':
            value = self.expression()
            self.expect(')')
            return value
        if text == '[':
            out = []
            while not self.take(']'):
                out.append(self.expression())
                if not self.take(','):
                    self.expect(']')
                    break
            return out
        if text == '{':
            return self.object()
        if text == 'new':
            name = self.peek()
            self.pos += 1
            return self.construct(name, self.arguments())
        if text in ('true', 'false', 'null', 'undefined'):
            return {'true': True, 'false': False, 'null': None, 'undefined': UNDEFINED}[text]
        return self.env.get(text, Symbol(text))

    def object(self):
        out = {}
        while not self.take('}'):
            if self.take('...'):
                out.update(self.unary())
            else:
                kind, text = self.tokens[self.pos]
                self.pos += 1
                if text == '[' and kind == 'punct':
                    key = self.expression()
                    self.expect(']')
                else:
                    key = unquote(text) if kind == 'string' else text
                value = self.expression() if self.take(':') else self.env[key]
                if value is not UNDEFINED:
                    out[key] = value
            if not self.take(','):
                self.expect('}')
                break
        return out

    def construct(self, name, args):
        """An option: (name, default, schema)."""
        fixed = {'EditorBooleanOption': 'boolean', 'EditorStringOption': 'string', 'EditorIntOption': 'integer',
                 'EditorFloatOption': 'number', 'EditorStringEnumOption': 'string', 'EditorEnumOption': 'string'}
        if name in ('SimpleEditorOption', 'BaseEditorOption', 'ComputedEditorOption'):
            return Option(args[1] if len(args) > 1 else None, args[3] if len(args) > 3 else None)
        if name not in fixed:
            return self.construct_class(name)
        rest = args[3:]
        extra = {}
        if name == 'EditorIntOption':
            extra = {'minimum': rest[0], 'maximum': rest[1]}
            rest = rest[2:]
        elif name == 'EditorFloatOption':
            rest = rest[1:]
            extra = dict(zip(('minimum', 'maximum'), rest[1:]))
        elif name == 'EditorStringEnumOption':
            extra, rest = {'enum': rest[0]}, rest[1:]
        elif name == 'EditorEnumOption':  # default, its string, the values, the conversion
            args[2], extra, rest = rest[0], {'enum': rest[1]}, rest[3:]
        schema = rest[0] if rest else None
        if schema not in (None, UNDEFINED):
            schema = {'type': fixed[name], 'default': args[2], **extra, **{k: v for k, v in schema.items() if k not in ('type', 'default', 'enum')}}
            return Option(args[1], schema)
        return Option(args[1], None)

    def construct_class(self, name):
        text = self.env['$text']
        m = re.search(rf'^(?:export )?class {name}\b[^{{]*? extends (\w+).*?^}}', text, re.S | re.M)
        if not m:
            return Symbol(name)  # not an option
        body = m[0]
        env = dict(self.env)
        statics = {}
        for s in re.finditer(r'static (?:readonly )?(\w+)\s*=\s*(.*?);\n', body):
            statics[s[1]] = Evaluator(s[2], env).expression()
        env[name] = statics
        start = body.index('constructor() {') + len('constructor() {')
        constructor = body[start:body.index('\n\t}', start)]
        for s in re.finditer(r'^\t\tconst (\w+)(?::[^=]*)? = (.*?);\n(?=\t\t\w|\n|\Z)', constructor, re.S | re.M):
            env[s[1]] = Evaluator(s[2], env).expression()
        call = Evaluator(constructor[constructor.index('super(') + 5:], env)
        return call.construct(m[1], call.arguments())


UNDEFINED = Symbol('undefined')


class Option(tuple):
    def __new__(cls, name, schema):
        return super().__new__(cls, (name, schema))


def constant(text, name, env):
    m = re.search(rf'^(?:export )?const {name}\b[^=\n]*=\s*', text, re.M)
    return Evaluator(re.sub(r'^Object\.freeze<\w+>\(', '(', text[m.end():]), env).expression()


def evaluate(system):
    options = (COMMON / 'config/editorOptions.ts').read_text()
    schema = (COMMON / 'config/editorConfigurationSchema.ts').read_text()
    env = {'platform': {'isMacintosh': system == 'darwin', 'isLinux': system == 'linux', 'isWindows': system == 'windows',
                        'isChrome': False, 'isEdge': False, 'isNative': True}, '$text': options}
    env['isMacintosh'], env['isLinux'] = system == 'darwin', system == 'linux'
    env['Constants'] = {'MAX_SAFE_SMALL_INTEGER': 1 << 30, 'MIN_SAFE_SMALL_INTEGER': -(1 << 30)}
    for enum in re.finditer(r'enum (\w+) \{(.*?)\n\}', options, re.S):
        members = re.findall(r"^\t(\w+)\s*=\s*'([^']*)'", enum[2], re.M)
        if members:
            env[enum[1]] = dict(members)
    fonts = (COMMON / 'config/fontInfo.ts').read_text()
    for name in ('DEFAULT_MAC_FONT_FAMILY', 'DEFAULT_WINDOWS_FONT_FAMILY', 'DEFAULT_LINUX_FONT_FAMILY'):
        for text in (fonts, options):
            if re.search(rf'const {name}\b', text):
                env[name] = constant(text, name, env)
    env['EDITOR_FONT_DEFAULTS'] = constant(fonts if 'const EDITOR_FONT_DEFAULTS' in fonts else options, 'EDITOR_FONT_DEFAULTS', env)
    env['EDITOR_MODEL_DEFAULTS'] = constant((COMMON / 'core/misc/textModelDefaults.ts').read_text(), 'EDITOR_MODEL_DEFAULTS', env)
    env['inUntrustedWorkspace'] = 'inUntrustedWorkspace'
    env['unicodeHighlightConfigKeys'] = constant(options, 'unicodeHighlightConfigKeys', env)
    env['MULTI_DIFF_EDITOR_SYNC_SPLIT_VIEW_SETTING'] = constant((COMMON / 'multiDiffEditor.ts').read_text(), 'MULTI_DIFF_EDITOR_SYNC_SPLIT_VIEW_SETTING', env)
    env['diffEditorDefaultOptions'] = constant((COMMON / 'config/diffEditor.ts').read_text(), 'diffEditorDefaultOptions', env)
    env['USUAL_WORD_SEPARATORS'] = constant((COMMON / 'core/wordHelper.ts').read_text(), 'USUAL_WORD_SEPARATORS', env)
    env['ConfigurationScope'] = {'WINDOW': 'window', 'LANGUAGE_OVERRIDABLE': 'language-overridable'}
    env['editorConfigurationBaseNode'] = {}
    env['editorGpuAcceleration'] = Option('experimentalGpuAcceleration', None)

    settings = dict(constant(schema, 'editorConfiguration', env)['properties'])
    for name, option in constant(options, 'EditorOptions', env).items():
        if not option[1] or option[1] is UNDEFINED:
            continue
        if 'type' in option[1] or 'anyOf' in option[1]:
            settings[f'editor.{option[0]}'] = option[1]
        else:
            settings.update(option[1])
    return {k: clean(v) for k, v in settings.items() if not DROPPED.fullmatch(k)}


def clean(value):
    if isinstance(value, dict):
        return {k: clean(v) for k, v in value.items() if k not in IGNORED_FIELDS and v is not UNDEFINED}
    if isinstance(value, list):
        return [clean(v) for v in value]
    if isinstance(value, Symbol):
        raise ValueError(f'unresolved {value}')
    return value


def merge(values):
    """One tree out of the trees of the three systems."""
    first = values['darwin']
    if all(v == first for v in values.values()):
        return first
    if all(isinstance(v, dict) and v.keys() == first.keys() for v in values.values()):
        return {k: merge({s: v[k] for s, v in values.items()}) for k in first}
    if all(isinstance(v, list) and len(v) == len(first) for v in values.values()):
        return [merge({s: v[i] for s, v in values.items()}) for i in range(len(first))]
    return {'$os': values}


def main():
    settings = merge({s: evaluate(s) for s in ('darwin', 'windows', 'linux')})
    OUT.parent.mkdir(parents=True, exist_ok=True)
    rows = ',\n'.join(f'{json.dumps(k)}:{json.dumps(v, ensure_ascii=False, separators=(",", ":"))}' for k, v in settings.items())
    OUT.write_text('{\n' + rows + '\n}\n')
    fields = set()

    def walk(v):
        if isinstance(v, dict):
            fields.update(v)
            for x in v.values():
                walk(x)
        elif isinstance(v, list):
            for x in v:
                walk(x)
    for s in settings.values():
        walk(s)
    print(len(settings), 'settings;', 'fields:', *sorted(fields))


if __name__ == '__main__':
    main()

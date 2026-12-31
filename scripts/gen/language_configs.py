#!/usr/bin/env python3
"""Generate assets/languages: which languages exist, which files belong to them and how they are edited.
Run: python3 -I scripts/gen/language_configs.py

Sources, the later ones win where two claim the same extension or file name:
  1. EXTENSION_TO_FILE_FORMAT of upstream/pierre, only for lexers of package `highlights` the other two have no language for
  2. upstream/monaco-editor/src/languages/definitions, only languages VS Code does not have
  3. upstream/vscode/extensions/*/package.json and the language configurations they name
Languages that no source has a configuration for, but that have a language server in src/lsp/servers.odin, are in OWN.
Grammars are ignored.

languages.json: an array of
  {id, names?, ext?, files?, patterns?, first?, mime?, primary?, hl?, conf?}
  names: absent = the id is the name, [] = no name. first: a regular expression. hl: the lexer in `highlights` if it is not
  the one named like the id. conf: a line of configurations.jsonl, from 0.
configurations.jsonl: one configuration per line, so that each can be parsed when it is needed:
  {line?, noIndent?, block?: [open, close], brackets?: [[open, close]], word?: R, inc?: R, dec?: R, next?: R, unindented?: R,
   enter?: [{before: R, after?: R, prev?: R, indent?: 1..3, append?, remove?}],
   close?: [[open, close, notIn, beforeText?: R]], surround?: [[open, close]], colorized?: [[open, close]], closeBefore?,
   offSide?, start?: R, end?: R, doc?: [open, close]}
  R: a pattern, or [pattern, flags]. notIn: 1 string, 2 comment, 4 regex.
"""
import json
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[2]
VSCODE = ROOT / 'upstream/vscode/extensions'
MONACO = ROOT / 'upstream/monaco-editor/src/languages/definitions'
PIERRE = ROOT / 'upstream/pierre/packages/diffs/src/utils/getFiletypeFromFileName.ts'
HIGHLIGHTS = ROOT / 'src/highlights/tables_generated.odin'
OUT = ROOT / 'assets/languages'

# Monaco languages that VS Code has under another id.
SAME_AS_VSCODE = {'shell': 'shellscript', 'pug': 'jade'}

# Lexers for ids `highlights` does not know, or knows as something else.
HIGHLIGHTS_NAMES = {
    'cuda-cpp': 'cuda', 'javascriptreact': 'jsx', 'typescriptreact': 'tsx', 'dockercompose': 'yaml', 'snippets': 'json',
    'prompt': 'markdown', 'instructions': 'markdown', 'chatagent': 'markdown', 'skill': 'markdown',
    'juliamarkdown': 'markdown', 'markdown_latex_combined': 'markdown', 'markdown-math': 'latex', 'cpp_embedded_latex': 'cpp',
    'mysql': 'sql', 'pgsql': 'sql', 'redshift': 'sql', 'msdax': 'dax', 'cameligo': 'ocaml', 'pascaligo': 'pascal',
    'st': 'plain',  # IEC 61131 structured text, not Smalltalk
}

# Written for this project, in the format of a language-configuration.json. `extensions` are added to those of the sources.
C_BRACKETS = [['{', '}'], ['[', ']'], ['(', ')']]
C_CLOSING = [{'open': o, 'close': c} for o, c in C_BRACKETS] + [{'open': '"', 'close': '"', 'notIn': ['string', 'comment']},
                                                              {'open': "'", 'close': "'", 'notIn': ['string', 'comment']}]
OPENS_BLOCK = r"""^((?!\/\/).)*(\{[^}"'`]*|\([^)"'`]*|\[[^\]"'`]*)$"""
OWN = {
    'odin': {
        'comments': {'lineComment': '//', 'blockComment': ['/*', '*/']},
        'brackets': C_BRACKETS,
        'autoClosingPairs': C_CLOSING + [{'open': '`', 'close': '`', 'notIn': ['string', 'comment']}],
        'surroundingPairs': C_BRACKETS + [['"', '"'], ["'", "'"], ['`', '`']],
        # `case` stands under `switch`, as odinfmt writes it.
        'indentationRules': {'increaseIndentPattern': OPENS_BLOCK + r'|^\s*case\b.*:\s*$',
                             'decreaseIndentPattern': r'^\s*([\}\]\)].*|case\b.*:\s*)$'},
        'folding': {'markers': {'start': r'^\s*//\s*#?region\b', 'end': r'^\s*//\s*#?endregion\b'}},
    },
    'zig': {
        'extensions': ['.zon'],
        'comments': {'lineComment': '//'},
        'brackets': C_BRACKETS,
        'autoClosingPairs': C_CLOSING,
        'surroundingPairs': C_BRACKETS + [['"', '"'], ["'", "'"], ['|', '|']],
        'indentationRules': {'increaseIndentPattern': OPENS_BLOCK, 'decreaseIndentPattern': r'^\s*[\}\]\)].*$'},
        # a multiline string goes on
        'onEnterRules': [{'beforeText': r'^\s*\\\\.*$', 'action': {'indent': 'none', 'appendText': '\\\\'}}],
        'folding': {'markers': {'start': r'^\s*//\s*#?region\b', 'end': r'^\s*//\s*#?endregion\b'}},
    },
}

# ---------------------------------------------------------------------------------------------------------------------
# The subset of TypeScript expressions the definitions are written in


class Regex(tuple):
    """(source, flags)"""


TOKEN = re.compile(r'''\s+|//[^\n]*|/\*.*?\*/|(?P<name>[A-Za-z_$][\w$]*)|(?P<num>\d+)|(?P<punct>\.\.\.|=>|[{}\[\]():,.+?;<>=])''', re.S)
ESCAPES = {'n': '\n', 't': '\t', 'r': '\r', 'b': '\b', 'f': '\f', 'v': '\v', '0': '\0', '\n': ''}
INDENT = {'None': 0, 'Indent': 1, 'IndentOutdent': 2, 'Outdent': 3}


class Js:
    def __init__(self, text, pos, env, globals_=None):
        self.text, self.pos, self.env = text, pos, env
        self.source = globals_ or text

    def skip(self):
        while m := TOKEN.match(self.text, self.pos):
            if m.lastgroup:
                return
            self.pos = m.end()

    def peek(self):
        self.skip()
        return self.text[self.pos:self.pos + 1]

    def take(self, s):
        self.skip()
        if self.text.startswith(s, self.pos):
            self.pos += len(s)
            return True
        return False

    def expect(self, s):
        if not self.take(s):
            raise SyntaxError(f'expected {s!r} at {self.text[self.pos:self.pos + 80]!r}')

    def name(self):
        self.skip()
        m = re.compile(r'[A-Za-z_$][\w$]*').match(self.text, self.pos)
        if not m:
            raise SyntaxError(f'expected a name at {self.text[self.pos:self.pos + 80]!r}')
        self.pos = m.end()
        return m[0]

    def string(self, quote):
        out = []
        while (c := self.text[self.pos]) != quote:
            self.pos += 1
            if c == '\\':
                e = self.text[self.pos]
                self.pos += 1
                if e in 'xu':
                    n = 2 if e == 'x' else 4
                    out.append(chr(int(self.text[self.pos:self.pos + n], 16)))
                    self.pos += n
                else:
                    out.append(ESCAPES.get(e, e))
            elif quote == '`' and c == '$' and self.text[self.pos] == '{':
                self.pos += 1
                out.append(str(self.expression()))
                self.expect('}')
            else:
                out.append(c)
        self.pos += 1
        return ''.join(out)

    def regex(self):
        start, in_class = self.pos, False
        while (c := self.text[self.pos]) != '/' or in_class:
            if c == '\\':
                self.pos += 1
            elif c == '[':
                in_class = True
            elif c == ']':
                in_class = False
            self.pos += 1
        source = self.text[start:self.pos]
        flags = re.compile('[a-z]*').match(self.text, self.pos + 1)
        self.pos = flags.end()
        return Regex((source, flags[0]))

    def expression(self):
        value = self.operand()
        while self.take('+'):
            value += self.operand()
        return value

    def operand(self):
        c = self.peek()
        if c and c in '\'"`':
            self.pos += 1
            return self.string(c)
        if c == '/':
            self.pos += 1
            return self.regex()
        if c == '(':
            self.pos += 1
            value = self.expression()
            self.expect(')')
            return value
        if c == '[':
            self.pos += 1
            out = []
            while not self.take(']'):
                if self.take('...'):
                    out += self.spread()
                else:
                    out.append(self.expression())
                if not self.take(','):
                    self.expect(']')
                    break
            return out
        if c == '{':
            self.pos += 1
            out = {}
            while not self.take('}'):
                q = self.peek()
                if q in '\'"':
                    self.pos += 1
                    key = self.string(q)
                else:
                    key = self.name()
                self.expect(':')
                out[key] = self.value()
                if not self.take(','):
                    self.expect('}')
                    break
            return out
        if c.isdigit():
            m = re.compile(r'\d+').match(self.text, self.pos)
            self.pos = m.end()
            return int(m[0])
        name = self.name()
        if name in ('true', 'false', 'null', 'undefined'):
            return {'true': True, 'false': False}.get(name)
        if name == 'new':
            if self.name() != 'RegExp':
                raise SyntaxError('new of something else than RegExp')
            self.expect('(')
            args = []
            while not self.take(')'):
                args.append(self.expression())
                self.take(',')
            source = args[0][0] if isinstance(args[0], Regex) else args[0]
            return Regex((source, args[1] if len(args) > 1 else ''))
        if name == 'languages':  # languages.IndentAction.X
            self.expect('.')
            self.name()
            self.expect('.')
            return INDENT[self.name()]
        value = self.env[name] if name in self.env else constant(self.source, name)
        while self.take('.'):
            member = self.name()
            if member == 'join':
                self.expect('(')
                separator = self.expression()
                self.expect(')')
                value = separator.join(value)
            else:
                value = value[member]
        return value

    def value(self):
        """An expression, or a function, which is skipped."""
        self.skip()
        if re.compile(r'(async\s+)?\([^()]*\)\s*(:\s*[\w<>.]+\s*)?=>').match(self.text, self.pos):
            depth = 0
            while True:
                c = self.text[self.pos]
                if c in '([{':
                    depth += 1
                elif c in ')]}':
                    if depth == 0:
                        return None
                    depth -= 1
                elif c == ',' and depth == 0:
                    return None
                self.pos += 1
        return self.expression()

    def spread(self):
        """...Array.from({ length: N }, (_, index) => (expression))"""
        m = re.compile(r'Array\.from\(\{ length: (\d+) \}, \(_, (\w+)\) => \(').match(self.text, self.pos)
        if not m:
            raise SyntaxError(f'unknown spread at {self.text[self.pos:self.pos + 80]!r}')
        out = []
        for i in range(int(m[1])):
            inner = Js(self.text, m.end(), {**self.env, m[2]: i}, self.source)
            out.append(inner.expression())
            inner.expect(')')
            inner.expect(')')
        self.pos = inner.pos
        return out


def constant(text, name):
    m = re.search(rf'^(?:export )?const {name}\b[^=\n]*=\s*(?:<[\w.]+>)?', text, re.M)
    if not m:
        raise NameError(name)
    return Js(text, m.end(), {}).expression()


# ---------------------------------------------------------------------------------------------------------------------
# Configurations


def pattern(r):
    """`g` and `y` have no meaning in configurations."""
    if r is None:
        return None
    if isinstance(r, str):
        return r
    source, flags = (r['pattern'], r.get('flags', '')) if isinstance(r, dict) else r
    flags = ''.join(c for c in flags if c not in 'gy')
    return [source, flags] if flags else source


def pair(p):
    return [p['open'], p['close']] if isinstance(p, dict) else list(p)


def auto_closing_pair(p):
    out = pair(p) + [0]
    if isinstance(p, dict):
        not_in = p.get('notIn') or []
        # Other kinds, like `identifier`, are ignored by the editor too.
        out[2] = sum(v for k, v in {'string': 1, 'comment': 2, 'regex': 4}.items() if k in not_in)
        if p.get('beforeText'):
            out.append(pattern(p['beforeText']))
    return out


def on_enter_rule(rule):
    action = rule['action']
    indent = action.get('indentAction', 0)
    if 'indent' in action:
        indent = {'none': 0, 'indent': 1, 'indentOutdent': 2, 'outdent': 3}[action['indent']]
    out = {'before': pattern(rule['beforeText']), 'after': pattern(rule.get('afterText')),
           'prev': pattern(rule.get('previousLineText')), 'indent': indent or None,
           'append': action.get('appendText'), 'remove': action.get('removeText')}
    return {k: v for k, v in out.items() if v is not None}


def configuration(conf):
    known = {'comments', 'brackets', 'wordPattern', 'indentationRules', 'onEnterRules', 'autoClosingPairs', 'surroundingPairs',
             'colorizedBracketPairs', 'autoCloseBefore', 'folding', '__electricCharacterSupport', '$schema'}
    if unknown := conf.keys() - known:
        raise ValueError(f'unknown configuration {unknown}')
    comments = conf.get('comments') or {}
    line = comments.get('lineComment')
    no_indent = None
    if isinstance(line, dict):
        no_indent = line.get('noIndent') or None
        line = line['comment']
    rules = conf.get('indentationRules') or {}
    folding = conf.get('folding') or {}
    markers = folding.get('markers') or {}
    doc = (conf.get('__electricCharacterSupport') or {}).get('docComment')
    colorized = conf.get('colorizedBracketPairs')
    out = {
        'line': line, 'noIndent': no_indent, 'block': comments.get('blockComment'),
        # VS Code reads empty lists as "not configured", except for the colorized pairs.
        'brackets': [pair(p) for p in conf.get('brackets') or []] or None,
        'word': pattern(conf.get('wordPattern')),
        'inc': pattern(rules.get('increaseIndentPattern')), 'dec': pattern(rules.get('decreaseIndentPattern')),
        'next': pattern(rules.get('indentNextLinePattern')), 'unindented': pattern(rules.get('unIndentedLinePattern')),
        'enter': [on_enter_rule(r) for r in conf.get('onEnterRules') or []] or None,
        'close': [auto_closing_pair(p) for p in conf.get('autoClosingPairs') or []] or None,
        'surround': [pair(p) for p in conf.get('surroundingPairs') or []] or None,
        'colorized': None if colorized is None else [pair(p) for p in colorized],
        'closeBefore': conf.get('autoCloseBefore'),
        'offSide': folding.get('offSide') or None,
        'start': pattern(markers.get('start')), 'end': pattern(markers.get('end')),
        'doc': pair({'close': '', **doc}) if doc else None,
    }
    return {k: v for k, v in out.items() if v is not None}


def parse_jsonc(text):
    out = re.sub(r'("(?:[^"\\]|\\.)*")|//[^\n]*|/\*.*?\*/', lambda m: m[1] or '', text, flags=re.S)
    out = re.sub(r'("(?:[^"\\]|\\.)*")|,(?=\s*[}\]])', lambda m: m[1] or '', out)
    return json.loads(out)


# ---------------------------------------------------------------------------------------------------------------------
# Languages


def entry(definition, conf):
    out = {'id': definition['id'], 'names': definition.get('aliases'), 'ext': definition.get('extensions'),
           'files': definition.get('filenames'), 'patterns': definition.get('filenamePatterns'),
           'first': definition.get('firstLine'), 'mime': definition.get('mimetypes'), 'conf': conf}
    return {k: v for k, v in out.items() if v is not None}


def vscode_languages():
    for path in sorted(VSCODE.glob('*/package.json')):
        for definition in json.loads(path.read_text()).get('contributes', {}).get('languages', []):
            file = definition.get('configuration')
            conf = configuration(parse_jsonc((path.parent / file).read_text())) if file else None
            out = entry(definition, conf)
            if file:
                out['primary'] = True
            yield out


def monaco_configuration(directory, loader):
    module = re.search(r"import\('\./([\w-]+)'\)(?:\.then\(\(m\) => m\.Tag(\w+?)Interpolation)?", loader)
    text = (directory / f'{module[1]}.ts').read_text()
    if module[2]:  # freemarker2: the configuration is made by a function of the tag syntax
        name = 'createLangConfiguration' + ('Auto' if module[2] == 'Auto' else '')
        env = {'ts': constant(text, f'TagSyntax{module[2]}')}
        start = re.compile(rf'^function {name}\(.*?\)[^{{]*\{{\s*return ', re.M).search(text).end()
        return Js(text, start, env).expression()
    if module[1] == 'javascript':
        text = (directory.parent / 'typescript/typescript.ts').read_text()
    return constant(text, 'conf')


def monaco_languages():
    for path in sorted(MONACO.glob('*/register.ts')):
        text = path.read_text()
        starts = [m.end() for m in re.finditer(r'registerLanguage\(', text)]
        for start, end in zip(starts, starts[1:] + [len(text)]):
            definition = Js(text, start, {}).expression()
            yield entry(definition, configuration(monaco_configuration(path.parent, text[start:end])))


def highlights_languages():
    text = HIGHLIGHTS.read_text()
    table = text[text.index('LANGUAGE_NAMES :='):]
    table = table[:table.index('\n}\n')]
    out = {}
    for names in re.findall(r'LANGUAGE_\w+ = \{([^}]*)\}', table):
        names = re.findall(r'"([^"]+)"', names)
        for name in names:
            out[name] = names[0]
    return out


def pierre_files():
    text = PIERRE.read_text()
    text = text[text.index('EXTENSION_TO_FILE_FORMAT: ExtensionFormatMap'):]
    body = re.sub(r'//[^\n]*', '', text[text.index('{') + 1:text.index('\n};')])
    for quoted, plain, language in re.findall(r"(?:'([^']+)'|([\w$]+))\s*:\s*'([^']+)'", body):
        yield quoted or plain, language


def display_name(name):
    special = {'json5': 'JSON5', 'jsonnet': 'Jsonnet', 'glsl': 'GLSL', 'csv': 'CSV', 'tsv': 'TSV', 'http': 'HTTP', 'cobol': 'COBOL',
               'qml': 'QML', 'nginx': 'NGINX', 'toml': 'TOML', 'ocaml': 'OCaml', 'viml': 'Vim Script', 'po': 'Gettext', 'llvm': 'LLVM IR',
               'cmake': 'CMake', 'common-lisp': 'Common Lisp', 'fortran-fixed-form': 'Fortran (Fixed Form)', 'bsl': '1C (Enterprise)',
               'fortran-free-form': 'Fortran (Free Form)', 'sdbl': '1C (Query)', 'wasm': 'WebAssembly', 'plsql': 'PL/SQL', 'kdl': 'KDL',
               'apl': 'APL', 'erb': 'ERB', 'sas': 'SAS', 'asm': 'Assembly', 'vhdl': 'VHDL', 'gdscript': 'GDScript',
               'gdshader': 'GDShader', 'gdresource': 'GDResource', 'powerquery': 'PowerQuery', 'zenscript': 'ZenScript', 'v': 'V'}
    return special.get(name) or name.replace('-', ' ').title()


def main():
    lexers = highlights_languages()
    vscode = list(vscode_languages())
    ids = {l['id'] for l in vscode}
    monaco = [l for l in monaco_languages() if SAME_AS_VSCODE.get(l['id'], l['id']) not in ids]
    ids |= {l['id'] for l in monaco}

    covered = {lexers.get(HIGHLIGHTS_NAMES.get(i, i)) for i in ids}
    claimed = {x.lower() for l in vscode + monaco for x in l.get('ext', []) + l.get('files', [])}
    pierre = {}
    for file, name in pierre_files():
        lexer = lexers.get(name)
        if lexer in covered or lexer in (None, 'plain'):
            continue
        is_name = file[0].isupper() and len(file) > 1 or file in ('justfile', 'git-rebase-todo')
        key = file if is_name else '.' + file
        if key.lower() in claimed:
            continue
        language = pierre.setdefault(lexer, {'id': lexer, 'names': [display_name(lexer)]})
        language.setdefault('files' if is_name else 'ext', []).append(key)

    for name, own in OWN.items():
        language = pierre[name]  # fails when a source gets a real configuration: then remove ours
        language['ext'] += own.get('extensions', [])
        language['conf'] = configuration({k: v for k, v in own.items() if k != 'extensions'})
        language['primary'] = True

    languages = [pierre[k] for k in sorted(pierre)] + monaco + vscode
    lines, numbers = [], {}
    without = []
    for l in languages:
        if 'conf' in l:
            line = json.dumps(l['conf'], ensure_ascii=False, separators=(',', ':'))
            if line not in numbers:
                numbers[line] = len(lines)
                lines.append(line)
            l['conf'] = numbers[line]
        name = HIGHLIGHTS_NAMES.get(l['id'], l['id'])
        if name != l['id']:
            assert name in lexers, name
            l['hl'] = name
        elif name not in lexers:
            without.append(name)

    OUT.mkdir(parents=True, exist_ok=True)
    rows = ',\n'.join(json.dumps(l, ensure_ascii=False, separators=(',', ':')) for l in languages)
    (OUT / 'languages.json').write_text(f'[\n{rows}\n]\n')
    (OUT / 'configurations.jsonl').write_text('\n'.join(lines) + '\n')
    print(f'{len(languages)} definitions ({len(pierre)} pierre, {len(monaco)} monaco, {len(vscode)} vscode), {len(lines)} configurations')
    print('without a lexer:', *sorted(set(without)))


if __name__ == '__main__':
    main()

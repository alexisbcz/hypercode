#!/usr/bin/env python3 -I
"""Lists `proc` literals that trigger a code generation bug of Odin dev-2026-09 (see docs/PORTING.md): inside a typed struct literal
that fills a field (`f = pkg.Type{call = proc...}`) inside the arguments of a call. They type-check, but their parameters may become undefined symbols when linking."""
import pathlib, re, sys

TOKEN = re.compile(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\\n])*"|`[^`]*`|\'(?:\\.|[^\'\\\n])+\'|[A-Za-z_]\w*|\n|[^\s\w]', re.S)
KEYWORDS = {'if', 'for', 'when', 'switch', 'return', 'in', 'do', 'else', 'case', 'struct', 'union', 'enum', 'bit_set', 'where', 'or_else', 'or_return'}

def scan(path):
    text, line, stack, prev, found, before = path.read_text(), 1, [], '', [], []
    header = False  # between `if`, `for`... and their block
    pending = None  # line of a `proc` whose body has not started
    for m in TOKEN.finditer(text):
        t = m[0]
        if t == '\n' or t.startswith(('//', '/*')) or t[0] in '`"\'':
            line += t.count('\n')
            if t == '\n': header = False if not any(k == '(' for k, _ in stack[-1:]) else header
            elif not t.startswith('/'): prev = 'lit'
            continue
        if t in ('if', 'for', 'when', 'switch'): header = True
        if t == 'proc': pending = (line, len(stack))
        elif t in '([':
            kind = 'call' if t == '(' and (re.match(r'\w', prev) and prev not in KEYWORDS and prev != 'proc' or prev in (')', ']')) else 'group'
            stack.append((kind, line))
        elif t in ')]':
            if stack: stack.pop()
        elif t == '{':
            if pending and pending[1] == len(stack):
                live = []
                for k, l in reversed(stack):
                    if k == 'body': break
                    live.append(k)
                if 'typed' in live and 'call' in live[live.index('typed'):]: found.append(pending[0])
                stack.append(('body', line)); pending = None
            elif header and prev != '=': stack.append(('body', line)); header = False
            elif re.match(r'[A-Za-z_]\w*$', prev) and prev not in KEYWORDS:
                i = len(before) - 1
                while i >= 2 and before[i - 1] == '.': i -= 2
                stack.append(('typed' if i >= 1 and before[i - 1] == '=' else 'plain', line))
            else: stack.append(('plain', line))
        elif t == '}':
            if stack: stack.pop()
        elif t in ',;' and pending and pending[1] == len(stack): pending = None
        prev = t
        before = before[-8:] + [t]
    return found

root = pathlib.Path(__file__).resolve().parent.parent
bad = [(p, l) for p in sorted((root / 'src').glob('*/*.odin')) for l in scan(p)]
for p, l in bad: print(f'{p.relative_to(root)}:{l}')
sys.exit(1 if bad else 0)

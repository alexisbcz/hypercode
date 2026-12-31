#!/usr/bin/env python3
"""Drafts src/highlights/lang_<name>.odin from upstream langs/<name>.wat.

    python3 -I scripts/gen/highlights_wat2odin.py <name>...        writes lang_<name>.odin
    python3 -I scripts/gen/highlights_wat2odin.py --stdout <name>  prints the draft

WAT here is fully structured S-expressions, so the control flow maps to `for`, `if`, `switch` and
labelled blocks without loss. The draft keeps upstream's names, order and comments; read
docs/HIGHLIGHTS.md for what to check in it. Afterwards run highlights_registry.py.
"""
import os
import re
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import highlights_wat as wat
from highlights_wat import Node, form, snake, ada

ATOM, UNARY, MUL, ADD, CMP, AND, OR, TERNARY = 10, 9, 7, 6, 5, 4, 3, 1

# language entry points that are not in the language table under that name
SCOPES = {
    "$emitCssTemplateBody": "css", "$emitHtmlTemplateBody": "html",
    "$hlJsStream": "javascript", "$hlJsxStream": "jsx", "$hlTsStream": "typescript",
    "$hlTsxStream": "tsx", "$hlTsrxStream": "tsrx", "$hlTsxExpressionStream": "tsx",
}
# procedures written by hand in Odin files the translator must not repeat
SKIP = {
    "common": {
        "$lexIsSpace", "$lexIsDigit", "$lexIsHex", "$lexIsIdentStart", "$lexIsNameStart", "$lexIsIdentContinue",
        "$lexKeywordLookup", "$lexKeywordValue", "$lexLowerCopy", "$lexFindEither", "$lexFindByte", "$templateByte",
        "$lexNestedScan",
    },
    "lexer-state": {"$streamClearCheckpoints"},
    "languages": {"$hlPlain", "$highlightLang", "$languageByName"},
    "embed": {"$embedLanguage", "$languageByName", "$embedAppend", "$embedFence", "$embedEnd", "$embedRegion"},
    "highlights": {"$highlight", "$highlightStream", "$streamResetGlobals"},
    "langs/js": {"$isKeyword"},
}
VEC = {
    "v128.or": "vec_or", "v128.and": "vec_and", "v128.xor": "vec_xor", "i8x16.eq": "vec_eq", "i8x16.ne": "vec_ne",
    "i8x16.le_u": "vec_le", "i8x16.ge_u": "vec_ge", "i8x16.gt_s": "vec_gt_signed", "i8x16.sub": "vec_sub",
    "i8x16.splat": "splat",
}
LETTERS = [bytes(range(65, 91)), bytes(range(97, 123))]
DIGITS = bytes(range(48, 58))


class Ex:
    __slots__ = ("code", "prec", "ty", "lit", "pat")

    def __init__(self, code, prec=ATOM, ty="u32", lit=False, pat=None):
        self.code, self.prec, self.ty, self.lit, self.pat = code, prec, ty, lit, pat


def paren(e, prec):
    """Parenthesised where the grammar needs it, and around bit operations inside other arithmetic."""
    if e.prec < prec or prec in (ADD, MUL, CMP + 1) and e.prec <= MUL and re.search(r" (&|\||~|<<|>>) ", strip_parens(e.code)):
        return "(" + e.code + ")"
    return e.code


class Label:
    def __init__(self, name, kind):
        self.name, self.kind, self.used, self.equiv = name, kind, False, frozenset()


class St:
    def __init__(self, kind, **k):
        self.kind, self.refs, self.pre = kind, set(), []
        self.__dict__.update(k)


def char(b):
    named = {10: "\\n", 13: "\\r", 9: "\\t", 39: "\\'", 92: "\\\\", 0: "\\x00"}
    return "'" + (named.get(b) or chr(b)) + "'"


def odin_string(bs):
    out = ""
    for b in bs:
        out += {10: "\\n", 13: "\\r", 9: "\\t", 34: '\\"', 92: "\\\\"}.get(b) or (chr(b) if 32 <= b < 127 else "\\x%02x" % b)
    return '"' + out + '"'


def byte_set(bs):
    """(set expression over ASCII, whether every byte >= 0x80 is a member)"""
    bs = set(bs)
    high = {b for b in bs if b >= 128}
    if high and len(high) != 128:
        raise ValueError("partial high byte set")
    bs -= high
    parts = []
    if set(LETTERS[0]) <= bs and set(LETTERS[1]) <= bs:
        parts.append("LETTERS")
        bs -= set(LETTERS[0]) | set(LETTERS[1])
    if set(LETTERS[0]) <= bs:
        parts.append("UPPER")
        bs -= set(LETTERS[0])
    if set(LETTERS[1]) <= bs:
        parts.append("LOWER")
        bs -= set(LETTERS[1])
    if set(DIGITS) <= bs:
        parts.append("DIGITS")
        bs -= set(DIGITS)
    if bs:
        lit = "{" + ", ".join(char(b) for b in sorted(bs)) + "}"
        parts.append(("Byte_Set" if parts else "") + lit)
    return " | ".join(parts), bool(high)


class Translator:
    def __init__(self, program):
        self.p = program
        self.proc_names = {self.fname(n) for n in program.funcs}

    # --- names ---
    def fname(self, name):
        name = self.p.alias.get(name, name)
        n = wat.RENAME.get(name) or snake(name)
        return n + "_" if n in wat.ODIN_KEYWORDS else n

    def lname(self, name):
        n = snake(name)
        if n == "len":
            n = "length"
        if n in wat.ODIN_KEYWORDS or n in self.proc_names or n in HELPERS:
            n += "_"
        return n

    def gname(self, name):
        return "h." + self.field(name)

    def field(self, name):
        n = snake(name)
        return {"end": "end", "hl": "hl"}.get(n, n)

    def region(self, name):
        return wat.REGIONS[name]

    # --- one function ---
    def func(self, f):
        self.f, self.temps, self.hoist, self.cur = f, 0, [], set()
        self.label_names = []
        self.out_bools = f.bools
        body = f.body
        sink = (lambda n: self.ret(n)) if f.result else None
        lines = []
        if f.name in self.p.lexers and not hasattr(f, "wrapper"):
            stmts = self.lexer_body(f, body)
        elif f.name in ("$hlEcmaImpl", "$hlAngularHtml"):
            stmts = self.lexer_body(f, body)
        elif f.result:
            stmts = self.seq(body[:-1]) + self.value(body[-1], self.ret, body[-1].pre if isinstance(body[-1], Node) else ())
        else:
            stmts = self.seq(body)
        if f.tail:
            stmts.append(St("comment", lines=list(f.tail)))
        stmts = self.flow(stmts, frozenset(), [])
        while stmts and stmts[-1].kind == "return" and stmts[-1].text is None and not stmts[-1].pre:
            stmts.pop()
        head = self.signature(f)
        pre = self.comments(f.pre)
        lines += [("// " + c).rstrip() for c in pre]
        lines.append(head + " {")
        assigned = set()
        self.collect_assigned(stmts, assigned)
        for v, _ in f.params:
            if v in assigned:
                n = self.lname(v)
                lines.append(f"\t{n} := {n}")
        scope = SCOPES.get(f.name) or next((l[0] for l in self.p.languages if l[1] == f.name), None)
        if scope:
            lines.append(f"\tlanguage_scope(h, {wat.language_name(scope)})")
        elif f.name == "$markdownCodeRange":
            lines.append("\tlanguage_scope(h, lang) // the body's own language, for its runs")
        elif f.name == "$streamEmbedRange":
            lines.append("\tlanguage_scope(h, embed_region_language(kind))")
        lines += self.declare(f, stmts)
        self.print(stmts, 1, lines)
        lines.append("}")
        return lines

    def signature(self, f):
        params = [("h: ^Lexer")] if f.name in self.p.uses_h else []
        group = []
        for i, (v, t) in enumerate(f.params):
            ty = self.type_of(v, f)
            group.append(self.lname(v))
            if i + 1 == len(f.params) or self.type_of(f.params[i + 1][0], f) != ty:
                params.append(", ".join(group) + ": " + ty)
                group = []
        res = ""
        if f.result:
            res = " -> " + ("bool" if f.name in self.p.bool_result else {"i32": "u32", "i64": "u64", "v128": "Vec"}[f.result])
        return f"{self.fname(f.name)} :: proc({', '.join(params)}){res}"

    def type_of(self, v, f):
        t = f.types[v]
        return "bool" if v in f.bools else {"i32": "u32", "i64": "u64", "v128": "Vec"}[t]

    def comments(self, cs):
        out = []
        for c in cs:
            def sub(m):
                n = m[0]
                if n in self.p.funcs:
                    return "`" + self.fname(n) + "`"
                if n in self.f.types:
                    return "`" + self.lname(n) + "`"
                if n in self.p.globals:
                    return "`" + self.gname(n) + "`"
                if n in self.p.tables:
                    return "`" + self.table(n) + "`"
                if n in wat.REGIONS:
                    r = self.region(n)
                    return "`" + (r[0] if not r[1] else r[0] if r[2] == "data" else "h." + r[0]) + "`"
                return n
            c = re.sub(r"\$(?:mem\.)?[A-Za-z]\w*", sub, c)
            c = re.sub(r"\$([A-Za-z]\w*)", lambda m: "`" + snake(m[1]) + "`", c)
            c = re.sub(r"``+", "`", c)
            out.append(c)
        return out

    # --- checkpoints and suspension, as buildHighlights' transformWat inserts them ---
    def lexer_body(self, f, body):
        lexer = f.name in self.p.lexers
        types = f.types
        carry = []
        base = ada(f.name[3:])
        if lexer:
            at = next(i for i, n in enumerate(body) if n.head == "call" and n[1] == "$lexEmitLeadingContinuation")
            live = Liveness().seq(body[at + 1 :], set())
            carry = [v for v, _ in f.locals if v in live]
        loop_at = next((i for i, n in enumerate(body) if n.head == "block" and any(isinstance(c, Node) and c.head == "loop" for c in n)), None)
        self.carry_type = (base + "_Carry", carry) if carry else None
        self.locals_type = None
        end = []
        if lexer:
            f.types["$streamRoot"] = "i32"
            f.bools.add("$streamRoot")
            end = [form("checkpoint-end", base, carry)]

        def prefix(nodes):
            out = []
            for n in nodes:
                out += self.seq([n])
                if lexer and n.head == "call" and n[1] == "$lexEmitLeadingContinuation":
                    s = St("line", text="stream_root = checkpoint_begin(h)", assigns={"$streamRoot"})
                    s.refs = {"$streamRoot"}
                    out.append(s)
                    if carry:
                        load = [self.raw(f"saved := h.checkpoints.{wat.safe(snake(base))}", set())]
                        load += [self.assign_raw(v, f"saved.{self.lname(v)}") for v in carry]
                        s = St("if", cond="stream_root && !h.stream_reset", neg="", then=load, els=[])
                        s.refs = {"$streamRoot"}
                        out.append(s)
            return out

        def checkpoint_end():
            if not lexer:
                return []
            if carry:
                fields = ", ".join(f"{self.lname(v)} = {self.lname(v)}" for v in carry)
                save = self.raw(f"checkpoint_save(h, &h.checkpoints.{wat.safe(snake(base))}, {base}_Carry{{{fields}}})", set(carry))
                done = [save, self.raw("h.stream_depth = false", set())]
            else:
                done = [self.raw("h.stream_depth = false", set())]
            s = St("if", cond="stream_root", neg="!stream_root", then=done, els=[])
            s.refs = {"$streamRoot"}
            return [s]

        if loop_at is None:
            out = [self.raw("h.live_entering = false", set())] + prefix(body)
            return out + checkpoint_end()
        first_loop = next(c for c in body[loop_at] if isinstance(c, Node) and c.head == "loop")
        rest = body[loop_at:]
        keep = [form("local.get", v) for v in carry] + ([form("local.get", "$streamRoot")] if lexer else [])
        carried = Liveness().seq(rest[:1] + rest[1:] + keep, set())
        order = [v for v, _ in f.params + f.locals if v in carried] + (["$streamRoot"] if "$streamRoot" in carried else [])
        self.locals_type = (base + "_Locals", order)
        f.types["$liveRoot"] = "i32"
        f.bools.add("$liveRoot")
        enter = St("line", text="live_root := live_enter(h)", assigns=set())
        load = [self.raw("h.live_suspended = false", set()), self.raw(f"saved := live_locals(h, {base}_Locals)^", set())]
        load += [self.assign_raw(v, f"saved.{self.lname(v)}") for v in order]
        resume = St("if", cond="h.live_suspended", neg="!h.live_suspended", then=load, els=prefix(body[:loop_at]))
        fields = ", ".join(f"{self.lname(v)} = {self.lname(v)}" for v in order)
        save = [
            self.raw(f"live_locals(h, {base}_Locals)^ = {{{fields}}}", set(order)),
            self.raw("h.live_suspended = true", set()),
            St("return", text=("false" if f.name in self.p.bool_result else "0") if f.result else None),
        ]
        stop = St("if", cond="live_root && h.ptr >= h.live_limit", neg="", then=save, els=[])
        self.suspend = (first_loop, stop)
        out = [enter, resume]
        tail = body[loop_at + 1 :]
        out += self.seq(body[loop_at : loop_at + 1])
        self.suspend = None
        if f.result:
            out += self.seq(tail[:-1]) + checkpoint_end() + self.value(tail[-1], self.ret, tail[-1].pre)
        else:
            out += self.seq(tail) + checkpoint_end()
        return out

    suspend = None

    def raw(self, text, refs):
        s = St("line", text=text, assigns=set())
        s.refs = set(refs)
        return s

    def assign_raw(self, v, text):
        s = St("assign", var=v, text=text, op="=", lit=False)
        s.refs = {v}
        s.rhs = set()
        return s

    # --- statements ---
    def seq(self, nodes):
        out = []
        for n in nodes:
            if not isinstance(n, Node):
                continue
            stmts = self.stmt(n)
            pre = self.comments(list(n.pre) + ([n.post] if n.post else []))
            if pre:
                if stmts:
                    stmts[0].pre = pre + stmts[0].pre
                else:
                    stmts = [St("comment", lines=pre)]
            out += stmts
        return out

    def body(self, n, start):
        out = self.seq(n[start:])
        if n.tail:
            out.append(St("comment", lines=self.comments(n.tail)))
        return out

    def with_hoist(self, make):
        saved, self.hoist = self.hoist, []
        refs, self.cur = self.cur, set()
        s = make()
        s.refs |= self.cur
        out = self.hoist + [s]
        self.hoist, self.cur = saved, refs
        return out

    def stmt(self, n):
        h = n.head
        if h == "local.set":
            return self.value(n[2], lambda v: self.set_local(n[1], v))
        if h == "global.set":
            return self.value(n[2], lambda v: self.set_global(n[1], v))
        if h == "return":
            if len(n) == 1:
                return [St("return", text=None)]
            return self.value(n[1], self.ret)
        if h == "if":
            return self.if_stmt(n[1], self.body(self.arm(n, "then"), 1), self.body(self.arm(n, "else"), 1))
        if h == "block":
            if any(isinstance(c, Node) and c.head == "result" for c in n):
                raise NotImplementedError("block result as a statement")
            named = isinstance(n[1], str)
            label = Label(snake(n[1]) if named else "block", "block")
            self.labels.append((n[1] if named else None, label))
            body = self.body(n, 2 if named else 1)
            self.labels.pop()
            s = St("block", label=label, body=body)
            return [s]
        if h == "loop":
            label = Label(snake(n[1]), "loop")
            self.labels.append((n[1], label))
            body = self.body(n, 2)
            self.labels.pop()
            if self.suspend and self.suspend[0] is n:
                body.insert(0, self.suspend[1])
            return [St("loop", label=label, body=body)]
        if h == "br":
            label, sink = self.find(n[1])
            if len(n) > 2:
                return self.value(n[2], sink) + [St("br", label=label)]
            return [St("br", label=label)]
        if h == "br_if":
            label, sink = self.find(n[1])
            if len(n) > 3:
                return self.if_stmt(n[3], self.value(n[2], sink) + [St("br", label=label)], [])
            return self.if_stmt(n[2], [St("br", label=label)], [])
        if h == "drop" and n[1].head == "br_if":
            return self.stmt(n[1])
        if h == "drop":
            return self.with_hoist(lambda: St("line", text=self.ex(n[1]).code, assigns=set()))
        if h == "call":
            return self.with_hoist(lambda: St("line", text=self.ex(n).code, assigns=set()))
        if h == "byte-switch":
            return self.byte_switch(n)
        if h == "nop":
            return []
        if h == "unreachable":
            return [St("line", text="unreachable()", assigns=set())]
        if ".store" in h:
            return self.store(n)
        if h == "memory.copy":
            return self.with_hoist(lambda: St("line", assigns=set(), text=f"copy_bytes(h, {self.u(n[1])}, {self.u(n[2])}, {self.u(n[3])})"))
        if h == "memory.fill":
            r = self.p.region_of(n[1], self.f)
            if r:
                name, size, _ = self.region(r)
                return self.with_hoist(lambda: St("line", assigns=set(),
                    text=f"mem_zero(h.{name}[{self.index(n[1], r)}:][:{self.scaled(n[3], size, r).code}])"))
            return self.with_hoist(lambda: St("line", assigns=set(), text=f"fill_bytes(h, {self.u(n[1])}, {self.u(n[2])}, {self.u(n[3])})"))
        raise NotImplementedError(h)

    labels = []

    def find(self, name):
        for key, item in reversed(self.labels):
            if key == name:
                return item if isinstance(item, tuple) else (item, None)
        raise KeyError(name)

    def arm(self, n, which):
        return next((a for a in n[1:] if isinstance(a, Node) and a.head == which), Node(["none"]))

    def if_stmt(self, cond, then, els):
        def make():
            c = self.ex(cond, "bool")
            count = len(self.hoist)
            neg = self.negate(cond)
            if len(self.hoist) != count:  # the second reading must not repeat side effects
                del self.hoist[count:]
                neg = Ex("!(" + c.code + ")", UNARY, "bool")
            return St("if", cond=c.code, neg=neg.code, then=then, els=els)

        return self.with_hoist(make)

    def set_local(self, v, n):
        def make():
            e = self.ex(n, self.type_of(v, self.f), var=v)
            name = self.lname(v)
            rhs = set(self.cur)
            op, text = "=", e.code
            m = re.match(re.escape(name) + r" ([-+|&]) ", text)
            if m and e.prec in (ADD, MUL) and self.type_of(v, self.f) != "bool":
                rest = text[m.end():]
                if m[1] in "+|" or not re.search(r" [-+|~] ", strip_parens(rest)):
                    if not (m[1] == "|" and re.search(r" [-+] ", strip_parens(rest))) and not (m[1] == "+" and re.search(r" [|~] ", strip_parens(rest))) and not (m[1] == "&" and re.search(r" (<<|>>|/|%|\*) ", strip_parens(rest))):
                        op, text = m[1] + "=", rest
            s = St("assign", var=v, text=text, op=op, lit=e.lit, full=e.code)
            s.rhs = rhs
            s.refs = {v}
            return s

        return self.with_hoist(make)

    def set_global(self, g, n):
        def make():
            if g == "$liveStackBytes":
                owner = self.p.funcs and self.f.file.split("/")[-1]
                if self.p.const(n) == 0:
                    return St("line", assigns=set(), text="live_stack_used(h, 0, 0)")
                return St("line", assigns=set(), text=f"live_stack_used(h, {wat.language_name(owner)}, {self.u(n)})")
            e = self.ex(n, self.global_type(g))
            name = self.gname(g)
            text = f"{name} = {e.code}"
            m = re.match(re.escape(name) + r" ([-+|&]) ", e.code)
            if m and e.prec in (ADD, MUL):
                rest = e.code[m.end():]
                bad = {"+": r" [|~] ", "-": r" [-+|~] ", "|": r" [-+] ", "&": r" (<<|>>|/|%|\*|\|) "}[m[1]]
                if not re.search(bad, strip_parens(rest)):
                    text = f"{name} {m[1]}= {rest}"
            return St("line", text=text, assigns=set())

        return self.with_hoist(make)

    def ret(self, n):
        ty = "bool" if self.f.name in self.p.bool_result else {"i32": "u32", "i64": "u64", "v128": "Vec"}[self.f.result]
        return self.with_hoist(lambda: St("return", text=self.ex(n, ty).code))

    def value(self, n, sink, pre=()):
        """Statements that hand the value of n to sink, pushing it into the arms of blocks and ifs."""
        out = self.value_(n, sink)
        if pre:
            out[0].pre = self.comments(pre) + out[0].pre
        return out

    def value_(self, n, sink):
        h = n.head
        if h in ("br", "return", "unreachable"):
            return self.stmt(n)
        if h == "loop":
            label = Label(snake(n[1]), "loop")
            self.labels.append((n[1], label))
            items = [c for c in n[2:] if not (isinstance(c, Node) and c.head == "result")]
            body = self.seq(items[:-1]) + self.value(items[-1], sink, items[-1].pre)
            self.labels.pop()
            return [St("loop", label=label, body=body)]
        if h == "block":
            label = Label(snake(n[1]), "block")
            self.labels.append((n[1], (label, sink)))
            items = [c for c in n[2:] if not (isinstance(c, Node) and c.head == "result")]
            body = self.seq(items[:-1])
            last = items[-1]
            body += self.stmt(last) if last.head in ("br", "return") else self.value(last, sink, last.pre)
            self.labels.pop()
            return [St("block", label=label, body=body)]
        if h == "if" and not self.simple(n):
            arms = []
            for which in ("then", "else"):
                a = self.arm(n, which)
                last = a[-1]
                arms.append(self.seq(a[1:-1]) + (self.stmt(last) if last.head in ("br", "return") else self.value(last, sink, last.pre)))
            cond = next(c for c in n[1:] if isinstance(c, Node) and c.head not in ("result", "then", "else"))
            return self.if_stmt(cond, *arms)
        return sink(n)

    def simple(self, n):
        """An if-expression whose arms are single plain expressions becomes a ternary."""
        for which in ("then", "else"):
            a = self.arm(n, which)
            if len(a) != 2 or a[1].pre or a.tail:
                return False
            bad = [False]

            def visit(m):
                if m.head in ("block", "local.tee", "br") or m.head == "if" and not self.simple(m):
                    bad[0] = True

            self.p.walk(a[1], visit)
            if bad[0]:
                return False
        return True

    def byte_switch(self, n):
        def make():
            on = self.ex(n[1])
            cases = []
            for c in n[2:]:
                keys, i = [], 1
                while i < len(c) and isinstance(c[i], str):
                    keys.append(wat.wat_string(c[i])[0] if c[i].startswith('"') else int(c[i]))
                    i += 1
                body = self.body(c, i)
                if c.pre or c.post:
                    body = [St("comment", lines=self.comments(list(c.pre) + ([c.post] if c.post else [])))] + body
                cases.append((", ".join(char(k) if 32 <= k < 127 or k in (9, 10, 13) else str(k) for k in keys), body))
            return St("switch", on=on.code, cases=cases)

        return self.with_hoist(make)

    # --- memory ---
    def address(self, n):
        off = 0
        for x in n[1:]:
            if isinstance(x, str) and x.startswith("offset="):
                off = int(x[7:], 0)
        kids = [x for x in n[1:] if isinstance(x, Node)]
        return kids, off

    def add_off(self, n, off):
        return form("i32.add", n, form("i32.const", wat.Atom(str(off)))) if off else n

    def store(self, n):
        kids, off = self.address(n)
        r = self.p.region_of(kids[0], self.f)
        size = {"i32.store": 32, "i32.store8": 8, "i32.store16": 16, "i64.store": 64, "v128.store": 128}[n.head]

        def make():
            if r:
                name, _, ty = self.region(r)
                idx = self.index(self.add_off(kids[0], off), r)
                v = self.ex(kids[1], "bool" if ty == "bool" else "u32")
                code = v.code if ty in ("bool", "u32") or v.lit else f"{ty}({v.code})"
                return St("line", text=f"h.{name}[{idx}] = {code}", assigns=set())
            addr = self.u(self.add_off(kids[0], off))
            v = self.ex(kids[1], {64: "u64", 128: "Vec"}.get(size, "u32"))
            return St("line", text=f"store{size}(h, {addr}, {v.code})", assigns=set())

        return self.with_hoist(make)

    def index(self, n, r):
        return self.scaled(n, self.region(r)[1], r).code

    def scaled(self, n, size, r):
        """A byte address inside region r as an element index."""
        terms, const = [], [0]

        def split(n, sign):
            h = n.head
            if h == "i32.add":
                split(n[1], sign)
                split(n[2], sign)
            elif h == "i32.sub" and (self.p.region_of(n[1], self.f) or self.p.const(n[2]) is not None):
                split(n[1], sign)
                split(n[2], -sign)
            elif h == "i32.const":
                m = re.fullmatch(r"(\$mem\.\w+)?([+-]?\d+)?", n[1])
                const[0] += sign * int(m[2] or 0)
            else:
                terms.append((sign, n))

        split(n, 1)
        out = ""
        for sign, t in terms:
            if self.p.region_of(t, self.f) or size == 1:
                e = self.ex(t, "u32")
            elif t.head == "i32.shl" and self.p.const(t[2]) is not None and (1 << self.p.const(t[2])) % size == 0:
                k = (1 << self.p.const(t[2])) // size
                e = self.ex(t[1], "u32")
                e = Ex(f"{paren(e, MUL)} * {k}", MUL) if k > 1 else e
            elif t.head == "i32.mul" and self.p.const(t[2]) % size == 0:
                k = self.p.const(t[2]) // size
                e = Ex(f"{paren(self.ex(t[1], 'u32'), MUL)} * {k}", MUL)
            else:
                e = Ex(f"{paren(self.ex(t, 'u32'), MUL)} / {size}", MUL)
            out += (" - " if sign < 0 else " + " if out else "") + (paren(e, MUL) if sign < 0 else e.code)
        c = const[0] // size
        if const[0] % size:
            raise NotImplementedError("unaligned region offset")
        if c > 0 and out.startswith(" - "):
            return Ex(f"{c}{out}", ADD)
        if c or not out:
            out += (f" + {c}" if c > 0 else f" - {-c}") if out else str(c)
        return Ex(out, ADD if " " in out else ATOM)

    def load(self, n):
        kids, off = self.address(n)
        bits, sign = {"i32.load": (32, 0), "i32.load8_u": (8, 0), "i32.load16_u": (16, 0), "i64.load": (64, 0),
                      "v128.load": (128, 0), "i64.load8_u": (8, 0)}[n.head]
        r = self.p.region_of(kids[0], self.f)
        if r:
            name, _, ty = self.region(r)
            idx = self.index(self.add_off(kids[0], off), r)
            if ty == "data":
                return Ex(f"u32({name}[{idx}])")
            code = f"h.{name}[{idx}]"
            if ty == "bool":
                return Ex(code, ATOM, "bool")
            return Ex(code if ty == "u32" else f"u32({code})")
        addr = self.u(self.add_off(kids[0], off))
        if bits == 8:
            e = Ex(f"byte_at(h, {addr})", ATOM, pat="byte")
            return Ex(f"u64({e.code})", ATOM, "u64") if n.head.startswith("i64") else e
        return Ex(f"load{bits}(h, {addr})", ATOM, {64: "u64", 128: "Vec"}.get(bits, "u32"))

    # --- expressions ---
    def u(self, n):
        return self.ex(n, "u32").code

    def temp(self, code, ty):
        self.temps += 1
        name = f"value{self.temps}" if self.temps > 1 else "value"
        while "$" + name in self.f.types:
            self.temps += 1
            name = f"value{self.temps}"
        v = "$" + name
        self.f.types[v] = {"u64": "i64", "Vec": "v128"}.get(ty, "i32")
        if ty == "bool":
            self.f.bools.add(v)
        s = St("assign", var=v, text=code, op="=", lit=False, full=code)
        s.rhs, s.refs = set(self.cur), {v} | set(self.cur)
        self.hoist.append(s)
        self.cur.add(v)
        return name

    def global_type(self, g):
        t = self.p.globals[g]["type"]
        return "bool" if g in self.p.bool_global else {"i32": "u32", "i64": "u64"}[t]

    def ex(self, n, want=None, var=None):
        e = self.natural(n, want)
        if want is None or e.ty == want:
            return e
        if want == "bool":
            if e.lit and e.code in ("0", "1"):
                return Ex("true" if e.code == "1" else "false", ATOM, "bool", False)
            return Ex(f"{paren(e, CMP + 1)} != 0", CMP, "bool")
        if want == "u32" and e.ty == "bool":
            if e.code in ("true", "false"):
                return Ex("1" if e.code == "true" else "0", ATOM, "u32", True)
            return Ex(f"u32({e.code})")
        if want == "u64" and e.ty == "bool":
            return Ex(f"u64({e.code})", ATOM, "u64")
        if e.lit:
            return Ex(e.code, e.prec, want, True)
        raise NotImplementedError(f"{e.ty} -> {want}: {e.code}")

    def bytey(self, n):
        """Does this expression hold one input byte? Then compare it with character literals."""
        h = n.head
        if h in ("i32.load8_u",):
            return True
        if h == "i32.or" and self.p.const(n[2]) == 32:
            return self.bytey(n[1])
        if h == "i32.sub":
            return False
        if h == "select":
            return self.bytey(n[1]) or self.bytey(n[2])
        if h == "call":
            return bool(re.search(r"Byte|byte", n[1]))
        if h in ("local.get", "local.tee"):
            if h == "local.tee" and self.bytey(n[2]):
                return True
            if n[1] not in self.byte_cache():
                return False
            return True
        return False

    def byte_cache(self):
        f = self.f
        if not hasattr(f, "byte_vars"):
            f.byte_vars = {v for v in f.types if re.fullmatch(r"\$(c\d?|b|quote|q|ch|next|prev|close|open|fence)", v)}
            if f.name in ("$scanToken",):
                f.byte_vars |= {"$after"}

            def visit(n):
                if n.head in ("local.set", "local.tee") and n[2].head in ("i32.load8_u", "call", "select"):
                    if self.bytey(n[2]):
                        f.byte_vars.add(n[1])

            for n in f.body:
                self.p.walk(n, visit)
            f.byte_vars -= {v for v in f.byte_vars if v in ("$close", "$open", "$next", "$q", "$prev") and not any(
                x.head == "local.set" and x[1] == v and x[2].head == "i32.load8_u" for x in getattr(f, "sites", []))}
            f.byte_vars -= f.bools
        return f.byte_vars

    def const_ex(self, n, other=None):
        text = n[1]
        if text.startswith('"'):
            bs = wat.wat_string(text)
            if len(bs) == 1:
                return Ex(char(bs[0]) if bs[0] < 128 else str(bs[0]), ATOM, "u32", True, pat=bs)
            bits = n.head[1:3]
            return Ex(f"pack{bits}({odin_string(bs)})", ATOM, "u" + bits, False, pat=bs)
        m = re.match(r"(\$mem\.\w+)([+-]\d+)?$", text)
        if m:
            if m[1] == "$mem.input":
                return Ex("INPUT")
            name, size, _ = wat.REGIONS[m[1]]
            if size:
                return self.scaled(n, size, m[1])
            off = int(m[2] or 0)
            return Ex(name + (f" {'+' if off > 0 else '-'} {abs(off)}" if off else ""), ADD if off else ATOM)
        if "$" in text:
            raise NotImplementedError(text)
        ty = "u" + n.head[1:3]
        if text.startswith("-"):
            v = int(text, 0)
            if v == -1:
                return Ex("NONE" if ty == "u32" else "~u64(0)", ATOM if ty == "u32" else UNARY, ty)
            return Ex(f"~{ty}({-v - 1})", UNARY, ty)
        v = int(text, 0)
        if other is not None and v in (9, 10, 13) + tuple(range(32, 127)) and not text.startswith("0x") and self.bytey(other):
            return Ex(char(v), ATOM, ty, True, pat=bytes([v]))
        return Ex(text, ATOM, ty, True, pat=v)

    def operand(self, n, other, want):
        if n.head in ("i32.const", "i64.const"):
            return self.const_ex(n, other)
        return self.ex(n, want)

    FLIP = {"eq": "ne", "ne": "eq", "lt": "ge", "ge": "lt", "gt": "le", "le": "gt"}
    SYM = {"eq": "==", "ne": "!=", "lt": "<", "ge": ">=", "gt": ">", "le": "<="}

    def compare(self, n, flip=False):
        ty, op = n.head.split(".")
        ty = "u" + ty[1:]
        if op == "eqz":
            a = n[1]
            if ty == "u32" and self.p.is_bool(a, self.f):
                return self.ex(a, "bool") if flip else self.negate(a)
            e = self.ex(a, ty)
            return Ex(f"{paren(e, CMP + 1)} {'!=' if flip else '=='} 0", CMP, "bool")
        signed = op.endswith("_s")
        op = op.split("_")[0]
        a, b = n[1], n[2]
        if flip:
            op = self.FLIP[op]
        ca, cb = self.p.const(a), self.p.const(b)
        # x == 0 / x != 0 / x == 1 on booleans
        if op in ("eq", "ne") and ty == "u32":
            for x, c in ((a, cb), (b, ca)):
                if c in (0, 1) and self.p.is_bool(x, self.f) and x.head != "i32.const":
                    return self.ex(x, "bool") if (op == "eq") == (c == 1) else self.negate(x)
            if self.p.is_bool(a, self.f) and self.p.is_bool(b, self.f):
                ea, eb = self.ex(a, "bool"), self.ex(b, "bool")
                return Ex(f"{paren(ea, CMP + 1)} {self.SYM[op]} {paren(eb, CMP + 1)}", CMP, "bool")
            m = self.match_text(a, b)
            if m:
                return Ex(("!" if op == "ne" else "") + m.code, UNARY if op == "ne" else ATOM, "bool", pat=m.pat if op == "eq" else None)
        elif op in ("eq", "ne"):
            m = self.match_text(a, b)
            if m:
                return Ex(("!" if op == "ne" else "") + m.code, UNARY if op == "ne" else ATOM, "bool", pat=m.pat if op == "eq" else None)
        cls = self.char_class(op, a, b)
        if cls:
            return cls
        ea, eb = self.operand(a, b, ty), self.operand(b, a, ty)
        if signed:
            def s(e, c):
                return str(c) if c is not None else f"i{ty[1:]}({e.code})"
            return Ex(f"{s(ea, ca)} {self.SYM[op]} {s(eb, cb)}", CMP, "bool")
        return Ex(f"{paren(ea, CMP + 1)} {self.SYM[op]} {paren(eb, CMP + 1)}", CMP, "bool", pat=("cmp", op, ea.code, eb))

    def char_class(self, op, a, b):
        """c - 'a' <= 25 and friends."""
        limit = self.p.const(b)
        if op not in ("le", "gt") or limit is None or a.head != "i32.sub":
            return None
        lo = a[2]
        if lo.head != "i32.const":
            return None
        lo = wat.wat_string(lo[1])[0] if lo[1].startswith('"') else (int(lo[1]) if re.fullmatch(r"\d+", lo[1]) else None)
        name = {(48, 9): "is_digit", (65, 25): "is_upper", (97, 25): "is_lower"}.get((lo, limit))
        if not name:
            return None
        x = a[1]
        if name == "is_lower" and x.head == "i32.or" and self.p.const(x[2]) == 32:
            name, x = "is_letter", x[1]
        return Ex(("!" if op == "gt" else "") + f"{name}({self.u(x)})", UNARY if op == "gt" else ATOM, "bool")

    def match_text(self, a, b):
        """load == "text", with or without a mask, reads as match_at."""
        if b.head not in ("i32.const", "i64.const"):
            return None
        mask = None
        if a.head in ("i32.and", "i64.and") and a[2].head.endswith(".const") and not a[2][1].startswith(('"', "$")):
            mask, a = int(a[2][1], 0), a[1]
        width = {"i32.load": 4, "i64.load": 8, "i32.load16_u": 2}.get(a.head)
        if width is None:
            return None
        if mask is not None:
            n = mask.bit_length() // 8
            if mask != (1 << (8 * n)) - 1:
                return None
            width = min(width, n)
        if b[1].startswith('"'):
            text = wat.wat_string(b[1])
        elif b[1].startswith("0x"):
            v = int(b[1], 0)
            text = v.to_bytes(8, "little")[:width]
            if v >> (8 * width):
                return None
        else:
            return None
        if len(text) != width or 0 in text:
            return None
        kids, off = self.address(a)
        if self.p.region_of(kids[0], self.f):
            return None
        base, off2 = self.linear(self.add_off(kids[0], off))
        at = base + (f" + {off2}" if off2 > 0 else f" - {-off2}" if off2 else "")
        return Ex(f"match_at(h, {at}, {odin_string(text)})", ATOM, "bool", pat=("match", base, off2, text))

    def linear(self, n):
        """(text without the constant part, constant part)"""
        off = 0
        while True:
            if n.head == "i32.add" and self.p.const(n[2]) is not None:
                off += self.p.const(n[2])
                n = n[1]
            elif n.head == "i32.sub" and self.p.const(n[2]) is not None:
                off -= self.p.const(n[2])
                n = n[1]
            else:
                return paren(self.ex(n, "u32"), ADD), off

    def negate(self, n):
        h = n.head
        if self.p.CMP.match(h):
            return self.compare(n, True)
        if h in ("i32.and", "i32.or") and (self.p.is_bool(n[1], self.f) and self.p.is_bool(n[2], self.f)) and self.p.const(n[2]) is None:
            pos = self.logic(n, "bool")
            if pos.prec >= UNARY:  # a recognised class such as is_space(c)
                return Ex(pos.code[1:], ATOM, "bool") if pos.code.startswith("!") else Ex("!" + pos.code, UNARY, "bool")
            if self.impure(n[2]):
                return Ex("!(" + pos.code + ")", UNARY, "bool")
            a, b = self.negate(n[1]), self.negate(n[2])
            op, prec = ("||", OR) if h == "i32.and" else ("&&", AND)
            return self.join(a, b, op, prec)
        if h == "i32.const":
            c = self.p.const(n)
            return Ex("false" if c else "true", ATOM, "bool")
        e = self.ex(n, "bool")
        if e.code.endswith(" != 0") and e.prec == CMP:
            return Ex(e.code[:-5] + " == 0", CMP, "bool")
        return Ex("!" + paren(e, UNARY), UNARY, "bool")

    def join(self, a, b, op, prec):
        return Ex(f"{paren(a, prec)} {op} {paren(b, prec if b.prec == prec else prec + 1)}", prec, "bool")

    def flat(self, n, head):
        if n.head == head and self.p.is_bool(n, self.f) and not (head == "i32.and" and (self.p.const(n[1]) == 1 or self.p.const(n[2]) == 1)):
            return self.flat(n[1], head) + self.flat(n[2], head)
        return [n]

    def logic(self, n, want):
        """and/or whose operands are all booleans, or that only decide a branch."""
        head = n.head
        parts = self.flat(n, head)
        if any(self.impure(p) for p in parts[1:]):
            # WAT evaluates both sides: `&` and `|` on booleans do too
            a = self.ex(n[1], "bool")
            count = len(self.hoist)
            b = self.ex(n[2], "bool")
            if len(self.hoist) > count and a.code not in ("true", "false"):
                new = self.hoist[count:]
                del self.hoist[count:]
                a = Ex(self.temp(a.code, "bool"), ATOM, "bool")
                self.hoist += new
            op, prec = ("&", MUL) if head == "i32.and" else ("|", ADD)
            return Ex(f"{paren(a, prec)} {op} {paren(b, prec + 1)}", prec, "bool")
        out = []
        i = 0
        while i < len(parts):
            item = self.char_group(parts, i, head)
            if item:
                e, i = item
            else:
                e = self.ex(parts[i], "bool")
                i += 1
            # "undefine" at p and "d" at p+8 is one word
            if head == "i32.and" and e.pat and out and out[-1].pat and e.pat[0] == out[-1].pat[0] == "match" and e.pat[1] == out[-1].pat[1]:
                _, base, o1, t1 = out[-1].pat
                _, _, o2, t2 = e.pat
                k = o2 - o1
                if 0 <= k <= len(t1) and t1[k:] == t2[: len(t1) - k]:
                    text = t1[:k] + t2
                    at = base + (f" + {o1}" if o1 > 0 else f" - {-o1}" if o1 else "")
                    out[-1] = Ex(f"match_at(h, {at}, {odin_string(text)})", ATOM, "bool", pat=("match", base, o1, text))
                    continue
            out.append(e)
        op, prec = ("&&", AND) if head == "i32.and" else ("||", OR)
        e = out[0]
        for x in out[1:]:
            e = self.join(e, x, op, prec)
        return e

    def char_group(self, parts, i, head):
        """c == 32 || c - 9 <= 4 -> is_space(c); a run of c == 'x' -> in_set(c, {...})."""
        want_eq = "eq" if head == "i32.or" else "ne"
        subject, values, j, space = None, [], i, False
        while j < len(parts):
            p = parts[j]
            if p.head == f"i32.{want_eq}" and p[2].head == "i32.const":
                raw = p[2][1]
                v = wat.wat_string(raw) if raw.startswith('"') else (bytes([int(raw)]) if re.fullmatch(r"\d+", raw) and int(raw) < 128 else None)
                if v is None or len(v) != 1:
                    break
                x, vs, is_space_part = p[1], [v[0]], False
            elif p.head == ("i32.le_u" if head == "i32.or" else "i32.gt_u") and p[1].head == "i32.sub" and self.p.const(p[1][2]) == 9 and self.p.const(p[2]) == 4:
                x, vs, is_space_part = p[1][1], [9, 10, 11, 12, 13], True
            elif p.head == "byteset.get" and head == "i32.or":
                x, vs, is_space_part = p[2], list(wat.wat_string(p[1])), False
                if any(b >= 128 for b in vs):
                    break
            else:
                break
            if subject is None:
                subject = x
            elif x != subject:
                break
            if x.head not in ("local.get",) and not self.bytey(x):
                break
            if any(isinstance(c, Node) for c in x) and self.impure(x):
                break
            values += vs
            space |= is_space_part
            j += 1
        s = set(values)
        if j - i < 2 or subject is None:
            return None
        if subject.head == "local.get" and not (self.bytey(subject) or any(parts[k][2][1].startswith('"') for k in range(i, j) if parts[k].head.startswith("i32.") and isinstance(parts[k][2][1], str))) and s not in ({10, 13}, {9, 32}, {9, 10, 11, 12, 13, 32}):
            return None
        name = {frozenset({10, 13}): "is_newline", frozenset({9, 32}): "is_blank", frozenset({9, 10, 11, 12, 13, 32}): "is_space"}.get(frozenset(s))
        x = self.u(subject)
        if name:
            code = f"{name}({x})"
        elif j - i >= 3 or space:
            code = f"in_set({x}, {byte_set(s)[0]})"
        else:
            return None
        return (Ex(("!" if head == "i32.and" else "") + code, UNARY if head == "i32.and" else ATOM, "bool"), j)

    def impure(self, n):
        bad = [False]

        def visit(m):
            if m.head == "local.tee" or m.head == "call" and m[1] in self.p.impure or m.head == "global.set":
                bad[0] = True

        self.p.walk(n, visit)
        return bad[0]

    def natural(self, n, want):
        h = n.head
        f = self.f
        if h in ("i32.const", "i64.const"):
            e = self.const_ex(n)
            return e
        if h == "enum.get":
            return Ex(wat.enum_const(self.p, n[1]), ADD if "+" in n[1] else ATOM)
        if h == "local.get":
            self.cur.add(n[1])
            return Ex(self.lname(n[1]), ATOM, self.type_of(n[1], f))
        if h == "global.get":
            g = self.p.globals[n[1]]
            if not g["mut"]:
                return self.natural(g["init"], want)
            return Ex(self.gname(n[1]), ATOM, self.global_type(n[1]))
        if h == "local.tee":
            e = self.ex(n[2], self.type_of(n[1], f))
            s = St("assign", var=n[1], text=e.code, op="=", lit=e.lit, full=e.code)
            s.rhs = set(self.cur)
            s.refs = {n[1]} | s.rhs
            self.hoist.append(s)
            self.cur.add(n[1])
            return Ex(self.lname(n[1]), ATOM, self.type_of(n[1], f))
        if h == "call":
            return self.call(n)
        if ".load" in h:
            return self.load(n)
        if self.p.CMP.match(h):
            return self.compare(n)
        if h == "byteset.get":
            s, high = byte_set(wat.wat_string(n[1]))
            x = self.u(n[2])
            if high:
                return Ex(f"{x} >= 0x80 || in_set({x}, {s})", OR, "bool") if s else Ex(f"{x} >= 0x80", CMP, "bool")
            return Ex(f"in_set({x}, {s})", ATOM, "bool")
        if h == "bitset.get":
            return Ex(f"lex_is({self.u(n[2])}, .{ada(n[1].split('.')[1])})", ATOM, "bool")
        if h == "enum-map.get":
            return Ex(f"{snake(n[1])}_of({self.u(n[2])})")
        if h in ("keyword-table.get", "keyword-table.value"):
            return Ex(f"keyword_{'group' if h.endswith('get') else 'value'}(h, &{self.table(n[1])}, {self.u(n[2])}, {self.u(n[3])})")
        if h in ("i32.and", "i32.or"):
            return self.and_or(n, want)
        if h == "select":
            return self.select(n, want)
        if h == "if":
            return self.if_value(n, want)
        if h == "block":
            ty = want or "u32"
            stmts = self.block_value(n, ty)
            return stmts
        if h in ("i64.extend_i32_u",):
            e = self.ex(n[1])
            return Ex(f"u64({e.code})", ATOM, "u64")
        if h == "i32.wrap_i64":
            return Ex(f"u32({self.ex(n[1], 'u64').code})")
        if h in ("i32.clz", "i32.ctz", "i32.popcnt"):
            return Ex(f"{ {'clz': 'leading_zeros', 'ctz': 'trailing_zeros', 'popcnt': 'count_ones'}[h[4:]]}({self.u(n[1])})")
        if h == "i32.rotl":
            return Ex(f"rotate_left({self.u(n[1])}, {self.u(n[2])})")
        if h == "i32.shr_s":
            return Ex(f"u32(i32({self.u(n[1])}) >> {self.u(n[2])})")
        if h in VEC:
            if h == "i8x16.splat":
                c = n[1]
                return Ex(f"splat({self.const_ex(c, form('i32.load8_u')).code if c.head == 'i32.const' else self.u(c)})", ATOM, "Vec")
            return Ex(f"{VEC[h]}({self.ex(n[1], 'Vec').code}, {self.ex(n[2], 'Vec').code})", ATOM, "Vec")
        if h == "i8x16.bitmask":
            return Ex(f"bitmask({self.ex(n[1], 'Vec').code})")
        if h == "v128.any_true":
            return Ex(f"bitmask({self.ex(n[1], 'Vec').code}) != 0", CMP, "bool")
        m = re.fullmatch(r"(i32|i64)\.(add|sub|mul|and|or|xor|shl|shr_u|div_u|rem_u)", h)
        if m:
            return self.arith(n, "u" + m[1][1:], m[2])
        raise NotImplementedError(h)

    def arith(self, n, ty, op):
        a, b = n[1], n[2]
        if op in ("add", "sub") and ty == "u32" and self.p.const(b) is not None:
            base, off = self.linear(n)
            if off == 0:
                return Ex(base, ATOM if " " not in strip_parens(base) else ADD)
            return Ex(f"{base} {'+' if off > 0 else '-'} {abs(off)}", ADD)
        if op == "add" and a.head == "i32.const" and (m := re.match(r"\$mem\.\w+", a[1])) and wat.REGIONS.get(m[0], (0, 0))[1]:
            return self.scaled(n, wat.REGIONS[m[0]][1], m[0])  # an address in a region is an element index
        if op == "add" and ty == "u32" and self.p.const(a) is not None:
            return self.arith(form(n.head, b, a), ty, op)
        ea = self.operand(a, b, ty)
        if ea.ty == "bool":
            ea = self.ex(a, ty)
        if op == "xor":
            if self.p.const(b) == -1 or b.head == "i64.const" and b[1] == "-1":
                return Ex("~" + paren(ea, UNARY), UNARY, ty)
            eb = self.operand(b, a, ty)
            return Ex(f"{paren(ea, ADD)} ~ {paren(eb, MUL)}", ADD, ty)
        if op in ("shl", "shr_u"):
            sym = "<<" if op == "shl" else ">>"
            c = int(b[1], 0) if b.head.endswith(".const") else None
            if c is not None:
                return Ex(f"{paren(ea, MUL) if not ea.lit else ty + '(' + ea.code + ')'} {sym} {c}", MUL, ty)
            eb = self.ex(b, ty)
            left = paren(ea, MUL) if not ea.lit else f"{ty}({ea.code})"
            return Ex(f"{left} {sym} ({paren(eb, MUL)} & {31 if ty == 'u32' else 63})", MUL, ty)
        eb = self.operand(b, a, ty)
        sym, prec = {"add": ("+", ADD), "sub": ("-", ADD), "or": ("|", ADD), "mul": ("*", MUL), "and": ("&", MUL),
                     "div_u": ("/", MUL), "rem_u": ("%", MUL)}[op]
        left = paren(ea, prec)
        mixed = prec == ADD and ea.prec == ADD and op == "or" and not re.search(r" \| ", strip_parens(ea.code))
        if mixed or prec == MUL and ea.prec == MUL and op != "and":
            left = f"({ea.code})"
        if prec == ADD and op in ("add", "sub") and re.search(r" [|~] ", strip_parens(ea.code)):
            left = f"({ea.code})"
        right = paren(eb, prec if op in ("add", "or") and re.search(r" [+] ", eb.code) and op == "add" and not re.search(r" [-|~] ", strip_parens(eb.code)) else prec + 1)
        return Ex(f"{left} {sym} {right}", prec, ty)

    def and_or(self, n, want):
        a, b = n[1], n[2]
        ba, bb = self.p.is_bool(a, self.f), self.p.is_bool(b, self.f)
        ca, cb = self.p.const(a), self.p.const(b)
        if n.head == "i32.and" and (ca == 1 or cb == 1):
            x = b if ca == 1 else a
            if self.p.is_bool(x, self.f):
                return self.ex(x, "bool")
            e = self.ex(x, "u32")
            return Ex(f"{paren(e, MUL)} & 1", MUL)
        if ba and bb:
            return self.logic(n, want)
        if want == "bool" and n.head == "i32.or":
            if self.impure(b):
                x, y = self.ex(a, "bool"), self.ex(b, "bool")
                return Ex(f"{paren(x, ADD)} | {paren(y, MUL)}", ADD, "bool")
            return self.join(self.ex(a, "bool"), self.ex(b, "bool"), "||", OR)
        return self.arith(n, "u32", n.head[4:])

    def effects(self, n):
        """(changes state, reads state another part could change)"""
        reads = [False]

        def visit(m):
            if m.head == "global.get" or ".load" in m.head or m.head == "call":
                reads[0] = True

        self.p.walk(n, visit)
        return self.impure(n), reads[0]

    def select(self, n, want):
        a, b, c = n[1:4]
        both = self.p.is_bool(a, self.f) and self.p.is_bool(b, self.f)
        ty = "bool" if want == "bool" and both else want if want in ("u32", "u64", "Vec") else ("bool" if both and not (self.p.const(a) is not None and self.p.const(b) is not None) else None)
        if want == "bool" and not both:
            ty = "u32"
        ca, cb = self.p.const(a), self.p.const(b)
        if ty == "bool":
            if ca == 1 and cb == 0:
                return self.ex(c, "bool")
            if ca == 0 and cb == 1:
                return self.negate(c)
            if ca == 0 and not self.impure(b):
                return self.join(self.negate(c), self.ex(b, "bool"), "&&", AND)
            if cb == 0 and not self.impure(a):
                return self.join(self.ex(c, "bool"), self.ex(a, "bool"), "&&", AND)
            if ca == 1 and not self.impure(b):
                return self.join(self.ex(c, "bool"), self.ex(b, "bool"), "||", OR)
        if ty is None:
            t = [self.natural(x, None).ty for x in (a, b) if self.p.const(x) is None and not (x.head == "i64.const")]
            ty = "u32" if any(x.head.startswith("i32") or x.head == "enum.get" for x in (a, b)) else (t or ["u64"])[0]
            if "bool" == ty:
                ty = "u32"
            if "u64" in t:
                ty = "u64"
        ea, eb = self.ex(a, ty), self.ex(b, ty)
        ia, ib, ic = self.impure(a), self.impure(b), self.impure(c)
        if ia or (ic and self.effects(a)[1]):
            ea = Ex(self.temp(ea.code, ty), ATOM, ty)
        if ib or (ic and self.effects(b)[1]):
            eb = Ex(self.temp(eb.code, ty), ATOM, ty)
        cond = self.ex(c, "bool")
        return Ex(f"{paren(ea, TERNARY + 1)} if {paren(cond, OR)} else {paren(eb, TERNARY + 1)}", TERNARY, ty, ea.lit and eb.lit)

    def if_value(self, n, want):
        cond = next(c for c in n[1:] if isinstance(c, Node) and c.head not in ("result", "then", "else"))
        ty = want or ("bool" if self.p.is_bool(n, self.f) else "u32")
        if want == "bool" and not self.p.is_bool(n, self.f):
            ty = "u32"
        if not self.simple(n):
            return self.spread(n, ty)
        a, b = self.arm(n, "then")[1], self.arm(n, "else")[1]
        ca, cb = self.p.const(a), self.p.const(b)
        c = self.ex(cond, "bool")
        if ty == "bool":
            if ca == 1:
                return self.join(c, self.ex(b, "bool"), "||", OR) if cb != 0 else c
            if cb == 0:
                return self.join(c, self.ex(a, "bool"), "&&", AND)
            if ca == 0:
                return self.join(self.negate(cond), self.ex(b, "bool"), "&&", AND)
        count = len(self.hoist)
        ea, eb = self.ex(a, ty), self.ex(b, ty)
        if len(self.hoist) != count:
            raise NotImplementedError("statements inside a ternary arm")
        return Ex(f"{paren(ea, TERNARY + 1)} if {paren(c, OR)} else {paren(eb, TERNARY + 1)}", TERNARY, ty, ea.lit and eb.lit)

    def spread(self, n, ty):
        """A value block or if inside a larger expression: compute it into a temporary first."""
        self.temps += 1
        name = f"value{self.temps}" if self.temps > 1 else "value"
        while "$" + name in self.f.types:
            self.temps += 1
            name = f"value{self.temps}"
        v = "$" + name
        self.f.types[v] = {"u64": "i64"}.get(ty, "i32")
        if ty == "bool":
            self.f.bools.add(v)
        self.hoist += self.value_(n, lambda x: self.set_local(v, x))
        self.cur.add(v)
        return Ex(name, ATOM, ty)

    block_value = spread

    def call(self, n):
        name = self.p.alias.get(n[1], n[1])
        g = self.p.funcs[name]
        args = ["h"] if name in self.p.uses_h else []
        codes = []
        for i, ((v, t), a) in enumerate(zip(g.params, n[2:])):
            ty = self.type_of(v, g)
            count = len(self.hoist)
            if a.head == "i32.const" and ty == "u32" and (v in ("$quote", "$q", "$a", "$b", "$c", "$x", "$esc", "$close", "$open") and re.fullmatch(r"\d+", a[1]) and int(a[1]) in (10, 13, 34, 39, 92, 32, 9)):
                e = Ex(char(int(a[1])), ATOM, "u32", True)
            else:
                e = self.ex(a, ty)
            if len(self.hoist) > count:
                # keep evaluation order: earlier arguments that read state go first
                new = self.hoist[count:]
                del self.hoist[count:]
                for j, (old, node, oty) in enumerate(codes):
                    if self.effects(node)[1] or self.effects(node)[0]:
                        codes[j] = (Ex(self.temp(old.code, oty)), node, oty)
                self.hoist += new
            codes.append((e, a, ty))
        args += [c[0].code for c in codes]
        ty = "bool" if name in self.p.bool_result else {"i32": "u32", "i64": "u64", "v128": "Vec", None: "void"}[g.result]
        return Ex(f"{self.fname(name)}({', '.join(args)})", ATOM, ty)

    def table(self, name):
        return snake(name)

    # --- control flow ---
    def terminates(self, stmts):
        for s in reversed(stmts):
            if s.kind == "comment":
                continue
            if s.kind in ("br", "return", "jump"):
                return True
            if s.kind == "if":
                return bool(s.els) and self.terminates(s.then) and self.terminates(s.els)
            return False
        return False

    def flow(self, stmts, follow, stack):
        """Resolves branches: dropped when they fall through, else break/continue."""
        out = []
        real = [i for i, s in enumerate(stmts) if s.kind != "comment"]
        last = real[-1] if real else -1
        i = 0
        while i < len(stmts):
            s = stmts[i]
            f = follow if i == last else frozenset()
            if s.kind == "br":
                if not (f & {s.label}):
                    out.append(self.resolve(s, stack))
                elif s.pre:
                    out.append(St("comment", lines=s.pre))
                # what follows an unconditional branch never runs
                out += [c for c in stmts[i + 1 :] if c.kind == "comment"]
                break
            if s.kind == "return":
                out.append(s)
                out += [c for c in stmts[i + 1 :] if c.kind == "comment"]
                break
            if s.kind == "if":
                s.then, s.els = self.flow(s.then, f, stack), self.flow(s.els, f, stack)
                if not [x for x in s.then if x.kind != "comment"] and [x for x in s.els if x.kind != "comment"]:
                    s.then, s.els = s.els, s.then
                    s.cond, s.neg = s.neg, s.cond
                    s.pre += [c for x in s.els for c in x.lines]
                    s.els = []
                out.append(s)
            elif s.kind == "block":
                s.label.equiv = f
                body = self.flow(s.body, f | {s.label}, stack + [("block", s.label, f)])
                if s.label.used:
                    s.body = body
                    out.append(s)
                else:
                    if body:
                        body[0].pre = s.pre + body[0].pre
                    out += body
                    if self.terminates(body):
                        break
            elif s.kind == "loop":
                s.label.equiv = f
                body = s.body
                core = [x for x in body if x.kind != "comment"]
                tail = core[-1] if core else None
                if tail is not None and tail.kind == "if" and not tail.els and tail.then and tail.then[-1].kind == "br" and tail.then[-1].label is s.label:
                    tail.then = tail.then[:-1]
                    tail.els = [St("exit", label=s.label)]
                elif not self.terminates(body):
                    body = body + [St("exit", label=s.label)]
                s.body = self.flow(body, frozenset({s.label}), stack + [("for", s.label, f)])
                out.append(s)
            elif s.kind == "exit":
                out.append(St("jump", text="break", label=None))
            elif s.kind == "switch":
                s.cases = [(k, self.flow(b, f, stack + [("switch", None, f)])) for k, b in s.cases]
                out.append(s)
            else:
                out.append(s)
            i += 1
        return out

    def resolve(self, s, stack):
        label = s.label
        breakable = [i for i, x in enumerate(stack) if x[0] in ("for", "switch")]
        loops = [i for i, x in enumerate(stack) if x[0] == "for"]
        targets = {label} | (label.equiv if label.kind == "block" else set())
        r = None
        for i in reversed(loops):
            if stack[i][1] in targets and (label.kind == "loop" or stack[i][1] is not label):
                if i == loops[-1]:
                    r = St("jump", text="continue", label=None)
                else:
                    stack[i][1].used = True
                    r = St("jump", text="continue", label=stack[i][1])
                break
        if r is None:
            at = next(i for i, x in enumerate(stack) if x[1] is label)
            for i in reversed(loops):
                if i > at and label in stack[i][2]:
                    if i == breakable[-1]:
                        r = St("jump", text="break", label=None)
                    else:
                        stack[i][1].used = True
                        r = St("jump", text="break", label=stack[i][1])
                    break
        if r is None:
            label.used = True
            r = St("jump", text="break", label=label)
        r.pre = s.pre
        return r

    # --- declarations ---
    def children(self, s):
        if s.kind == "if":
            return [s.then, s.els]
        if s.kind in ("block", "loop"):
            return [s.body]
        if s.kind == "switch":
            return [b for _, b in s.cases]
        return []

    def refs(self, s):
        r = set(s.refs) | getattr(s, "rhs", set())
        for c in self.children(s):
            for x in c:
                r |= self.refs(x)
        return r

    def collect_assigned(self, stmts, out):
        for s in stmts:
            if s.kind == "assign":
                out.add(s.var)
            out |= getattr(s, "assigns", set())
            for c in self.children(s):
                self.collect_assigned(c, out)

    def first_use(self, stmts, v):
        """'read' when v can be read before it is written, else 'write', 'maybe' or 'none'."""
        state = "none"
        for s in stmts:
            if s.kind == "assign":
                if v in s.rhs or (s.var == v and s.op != "="):
                    return "read"
                if s.var == v:
                    return "write"
            elif v in s.refs and v not in getattr(s, "assigns", set()):
                return "read"
            elif v in getattr(s, "assigns", set()):
                return "write"
            kids = [self.first_use(c, v) for c in self.children(s)]
            if "read" in kids:
                return "read"
            if s.kind == "if" and kids == ["write", "write"]:
                return "write"
            if "write" in kids or "maybe" in kids:
                state = "maybe"
        return state

    def declare(self, f, stmts):
        top = []
        for v, t in list(f.types.items()):
            if v in dict(f.params):
                continue
            lst, where = stmts, None
            while True:
                using = [s for s in lst if v in self.refs(s)]
                if not using:
                    break
                s = using[0]
                if s.kind == "assign" and s.var == v and v not in s.rhs and s.op == "=":
                    s.decl = True
                    where = "inline"
                    break
                if len(using) == 1 and v not in (set(s.refs) | getattr(s, "rhs", set())):
                    subs = [c for c in self.children(s) if any(v in self.refs(x) for x in c)]
                    if len(subs) == 1:
                        lst = subs[0]
                        continue
                if lst is not stmts and self.first_use(lst[lst.index(s):], v) != "read":
                    d = St("line", text=f"{self.lname(v)}: {self.type_of(v, f)}", assigns=set())
                    d.refs = {v}
                    lst.insert(lst.index(s), d)
                    where = "inline"
                    break
                where = "top"
                break
            if where == "top":
                top.append(v)
        lines, group, ty = [], [], None

        def flush():
            if group:
                text = "\t" + ", ".join(group) + ": " + ty
                lines.append(text)
            group.clear()

        for v in top:
            t = self.type_of(v, f)
            c = f.local_comments.get(v)
            if c:
                flush()
                lines.extend("\t// " + x for x in self.comments(c))
                lines.append(f"\t{self.lname(v)}: {t}")
                ty = None
                continue
            if t != ty or len(group) >= 8:
                flush()
                ty = t
            group.append(self.lname(v))
        flush()
        for v, c in f.local_comments.items():
            if v not in top:
                self.pending_comments.setdefault(v, self.comments(c))
        return lines

    pending_comments = {}

    # --- printing ---
    def print(self, stmts, depth, out):
        tab = "\t" * depth
        for s in stmts:
            if s.kind == "assign" and getattr(s, "decl", False):
                for c in self.pending_comments.pop(s.var, []):
                    out.append(tab + "// " + c)
            if s.kind != "loop":
                out += [(tab + "// " + c).rstrip() for c in s.pre]
            if s.kind == "comment":
                out += [(tab + "// " + c).rstrip() for c in s.lines]
            elif s.kind == "line":
                self.line(tab, s.text, out)
            elif s.kind == "assign":
                name = self.lname(s.var)
                ty = self.type_of(s.var, self.f)
                if getattr(s, "decl", False):
                    if s.lit or re.fullmatch(r"-?\w+", s.text) and s.text[0].isdigit() or s.text.startswith("'"):
                        self.line(tab, f"{name}: {ty} = {s.text}", out)
                    else:
                        self.line(tab, f"{name} := {s.text}", out)
                elif s.op in ("+=", "-=") and False:
                    pass
                else:
                    self.line(tab, f"{name} {s.op} {s.text}", out)
            elif s.kind == "return":
                self.line(tab, "return" + (f" {s.text}" if s.text is not None else ""), out)
            elif s.kind == "jump":
                out.append(tab + s.text + (f" {self.label_name(s.label)}" if s.label else ""))
            elif s.kind == "block":
                out.append(f"{tab}{self.label_name(s.label)}: {{")
                self.print(s.body, depth + 1, out)
                out.append(tab + "}")
            elif s.kind == "loop":
                self.loop(s, depth, out)
            elif s.kind == "if":
                self.if_print(s, depth, out)
            elif s.kind == "switch":
                out.append(f"{tab}switch {s.on} {{")
                for keys, body in s.cases:
                    out.append(f"{tab}case {keys}:")
                    self.print(body, depth + 1, out)
                out.append(tab + "}")
            else:
                raise NotImplementedError(s.kind)

    def label_name(self, label):
        """Unique in the procedure: Odin rejects a nested label that repeats an outer one."""
        for l, n in self.label_names:
            if l is label:
                return n
        base = n = self.label_base(label)
        k = 2
        while n in {x for _, x in self.label_names}:
            n = f"{base}{k}"
            k += 1
        self.label_names.append((label, n))
        return n

    label_names = []

    def label_base(self, label):
        n = label.name
        if n in wat.ODIN_KEYWORDS or n in {self.lname(v) for v in self.f.types} or n in self.proc_names or n in HELPERS:
            n += "_loop" if label.kind == "loop" else "_block"
        return n

    def loop(self, s, depth, out):
        tab = "\t" * depth
        head = "for"
        body = s.body
        if body and body[0].kind == "if" and not body[0].els and len(body[0].then) == 1 and not body[0].then[0].pre:
            j = body[0].then[0]
            if j.kind == "jump" and j.text == "break" and j.label in (None, s.label) and "\n" not in body[0].neg:
                if j.label is not None:
                    pass
                head = "for " + body[0].neg
                s.pre = s.pre + body[0].pre
                body = body[1:]
        out += [(tab + "// " + c).rstrip() for c in s.pre]
        prefix = f"{self.label_name(s.label)}: " if s.label.used else ""
        self.line(tab, f"{prefix}{head} {{", out)
        self.print(body, depth + 1, out)
        out.append(tab + "}")

    def if_print(self, s, depth, out, lead=""):
        tab = "\t" * depth
        if not s.then and not s.els:
            return
        self.line(tab, f"{lead}if {s.cond} {{", out)
        self.print(s.then, depth + 1, out)
        els = s.els
        if els:
            if len(els) == 1 and els[0].kind == "if" and not els[0].pre:
                self.if_print(els[0], depth, out, "} else ")
                return
            out.append(tab + "} else {")
            self.print(els, depth + 1, out)
        out.append(tab + "}")

    def line(self, tab, text, out):
        width = 120 - 4 * len(tab)
        if len(text) <= width or "//" in text:
            out.append(tab + text)
            return
        # break after the loosest operators
        for op in (" || ", " && ", " | ", ", "):
            depth, cuts, best = 0, [], None
            quote = None
            i = 0
            levels = {}
            while i < len(text):
                c = text[i]
                if quote:
                    if c == "\\":
                        i += 1
                    elif c == quote:
                        quote = None
                elif c in "\"'":
                    quote = c
                elif c in "([{":
                    depth += 1
                elif c in ")]}":
                    depth -= 1
                elif text.startswith(op, i):
                    levels.setdefault(depth, []).append(i + len(op))
                i += 1
            if levels:
                cuts = levels[min(levels)]
                parts, start, cur = [], 0, ""
                bounds = cuts + [len(text)]
                for b in bounds:
                    piece = text[start:b]
                    if cur and len(cur) + len(piece) > width:
                        parts.append(cur)
                        cur = piece
                    else:
                        cur += piece
                    start = b
                parts.append(cur)
                if len(parts) > 1 or op == ", ":
                    out.append(tab + parts[0].rstrip())
                    for p in parts[1:]:
                        if len(p) > width - 4 and op != ", ":
                            self.line(tab + "\t", p.rstrip(), out)
                        else:
                            out.append(tab + "\t" + p.rstrip())
                    return
        out.append(tab + text)

    # --- one file ---
    def file(self, module):
        self.f = Func0()
        p = self.p
        body = []
        name = module.split("/")[-1]
        tag = ada(name)
        globs = [(g, d) for g, d in p.globals.items() if d["file"] == module and d["mut"]]
        regions = [(r, d) for r, d in p.regions.items() if d["file"] == module and r in wat.REGIONS and wat.REGIONS[r][1] and wat.REGIONS[r][2] != "data"]
        if module.startswith("langs/"):
            for suffix, items, regs, doc in (
                ("Stream", [g for g in globs if g[0] in p.captured], [r for r in regions if r[0] == "$mem.markdownFenceStack"],
                 "Kept between chunks and in every live line state."),
                ("State", [g for g in globs if g[0] not in p.captured], [r for r in regions if r[0] != "$mem.markdownFenceStack"], None),
            ):
                if not items and not regs:
                    continue
                if doc:
                    body.append("// " + doc)
                body.append(f"{tag}_{suffix} :: struct{' #packed' if suffix == 'Stream' else ''} {{")
                for g, d in items:
                    body += ["\t// " + c for c in self.comments(d["comment"])]
                    init = "" if d["init"][1] in ("0",) else f" // starts as {self.const_ex(d['init']).code}, see {snake(name)}_init"
                    body.append(f"\t{self.field(g)}: {self.global_type(g)},{init}")
                for r, d in regs:
                    field, size, ty = wat.REGIONS[r]
                    body.append(f"\t{field}: [{d['size'] // size}]{ty},")
                body += ["}", ""]
            inits = [(g, d) for g, d in globs if d["init"][1] != "0"]
            if inits:
                body += ["// Called once per Lexer, see registry_generated.odin.", f"{snake(name)}_init :: proc(h: ^Lexer) {{"]
                body += [f"\t{self.gname(g)} = {self.const_ex(d['init']).code}" for g, d in inits]
                body += ["}", ""]
        for r in ("$mem.jsonStack", "$mem.tomlStack", "$mem.bloodStack"):
            if p.regions[r]["file"] == module:
                body += [f"{snake(name)}_live_stack :: proc(h: ^Lexer) -> []u8 {{",
                         f"\treturn (([^]u8)(&h.{wat.REGIONS[r][0]}))[:size_of(h.{wat.REGIONS[r][0]})]", "}", ""]
        for r, d in p.data.items():
            if d["file"] == module and r in wat.REGIONS:
                body += ["@(rodata)", f"{wat.REGIONS[r][0]} := {odin_string(d['bytes'])}", ""]
        if module == "langs/js":
            body += self.lex_enum()
        for m, d in p.enum_maps.items():
            if d["file"] == module:
                body += self.enum_map(m, d)
        tables = [(t, d) for t, d in p.tables.items() if d["file"] == module]
        for t, d in tables:
            body += self.keyword_table(t, d)
        skip = SKIP.get(module, set())
        for f in p.funcs.values():
            if f.file != module or f.name in skip or f.name in p.alias or f.body is None:
                continue
            self.carry_type = self.locals_type = None
            self.labels = []
            self.pending_comments = {}
            if hasattr(f, "wrapper"):
                lines = self.wrapper(f)
            else:
                try:
                    lines = self.func(f)
                except Exception as e:
                    raise RuntimeError(f"{module} {f.name}: {e!r}") from e
            for kind, doc in ((self.carry_type, "Saved when a chunk ends and loaded when the next one starts."),
                              (self.locals_type, "Saved when the main loop stops inside a long line.")):
                if kind and kind[1]:
                    body.append("// " + doc)
                    body.append(f"{kind[0]} :: struct #packed {{")
                    by = {}
                    for v in kind[1]:
                        by.setdefault(self.type_of(v, f), []).append(self.lname(v))
                    for ty, names in by.items():
                        self.line("\t", ", ".join(names) + f": {ty},", body)
                    body += ["}", ""]
            body += lines + [""]
        return body

    def wrapper(self, f):
        v = f.wrapper
        self.f = f
        lines = ["// " + c for c in self.comments(f.pre)] + [self.signature(f) + " {"]
        scope = next((l[0] for l in self.p.languages if l[1] == f.name), None)
        if scope:
            lines.append(f"\tlanguage_scope(h, {wat.language_name(scope)})")
        for g, value in v["globals"]:
            n = self.gname(g)
            val = ("true" if value == "1" else "false") if g in self.p.bool_global else value
            if g in self.p.globals and self.p.globals[g]["mut"]:
                pass
            lines.append(f"\tsaved_{self.field(g)} := {n}")
            lines.append(f"\t{n} = {val}")
            lines.append(f"\tdefer {n} = saved_{self.field(g)}")
        self.temps, self.hoist, self.cur = 0, [], set()
        call = self.ex(f.body[0]).code
        lines.append("\t" + ("return " if f.result else "") + call)
        lines.append("}")
        return lines

    def keyword_table(self, t, d):
        out = [("// " + c).rstrip() for c in self.comments(d["node"].pre)]
        out.append(f"{self.table(t)} := Keyword_Table{{groups = {{")
        for i, g in enumerate(d["groups"]):
            out += ["\t// " + c for c in self.comments(list(g.pre) + ([g.post] if g.post else []))]
            items = [x for x in g[1:] if isinstance(x, str)]
            value = "0"
            if items and not items[0].startswith('"'):
                raw = items.pop(0)
                value = wat.enum_const(self.p, raw) if raw.startswith("$") else str(int(raw)) if int(raw) >= 0 else "NONE"
            words = [wat.wat_string(w).decode("latin-1") for w in items]
            if any(" " in w for w in words):
                raise NotImplementedError("space in keyword")
            line, lines = "", []
            for w in words:
                if line and len(line) + len(w) > 88:
                    lines.append(line)
                    line = ""
                line += (" " if line else "") + w
            lines.append(line)
            text = " +\n\t\t".join(odin_string((l + (" " if k + 1 < len(lines) else "")).encode("latin-1")) for k, l in enumerate(lines))
            out.append(f"\t{{{value}, {text}}}," if len(lines) == 1 else f"\t{{{value},\n\t\t{text}}},")
        proc = self.table(t)
        out += ["}}", "", "@(init, private = \"file\")", f"{proc}_init :: proc \"contextless\" () {{", f"\tkeyword_table_init(&{proc})", "}", ""]
        return "\n".join(out).split("\n")

    def lex_enum(self):
        p = self.p
        out = ["// Tokens of the ECMAScript scanner."]
        for i, (m, pre, post) in enumerate(p.enums["$Lex"]):
            out += ["// " + c for c in self.comments(list(pre) + ([post] if post else []))]
            out.append(f"{wat.enum_const(p, '$Lex.' + m)}: u32 : {i}")
        bits = p.bitsets["$LexBits"]
        out += ["", "Lex_Flag :: enum u8 {"]
        for s in bits["sets"]:
            if isinstance(s, Node):
                out += ["\t// " + c for c in self.comments(list(s.pre))]
                out.append(f"\t{ada(s[0])},")
        out += ["}", "", "@(private = \"file\", rodata)", f"LEX_FLAGS := [{len(p.enums['$Lex'])}]bit_set[Lex_Flag; u8] {{"]
        for m, _, _ in p.enums["$Lex"]:
            fl = [ada(s[0]) for s in bits["sets"] if isinstance(s, Node) and f'"{m}"' in s[1:]]
            if fl:
                out.append(f"\t{wat.enum_const(p, '$Lex.' + m)} = {{{', '.join('.' + x for x in fl)}}},")
        out += ["}", "", "lex_is :: #force_inline proc(lex: u32, flag: Lex_Flag) -> bool {", "\treturn flag in LEX_FLAGS[lex]", "}", ""]
        # the packed keyword table: displacements, descriptors, then token byte + word records
        raw = p.data["$mem.tsxWords"]["bytes"]
        words = []
        for i in range(64):
            entry = raw[16 + 2 * i] | raw[17 + 2 * i] << 8
            if entry:
                n, at = entry >> 9, 143 + (entry & 511)
                words.append((raw[at], raw[at + 1 : at + 1 + n].decode()))
        words.sort()
        out.append("ecma_words := Keyword_Table{groups = {")
        for v, w in words:
            out.append(f"\t{{{wat.enum_const(p, '$Lex.' + p.enums['$Lex'][v][0])}, \"{w}\"}},")
        out += ["}}", "", "@(init, private = \"file\")", "ecma_words_init :: proc \"contextless\" () {", "\tkeyword_table_init(&ecma_words)", "}", "",
                "// The keyword or contextual word at [start, end), or LEX_INVALID.",
                "is_keyword :: proc(h: ^Lexer, start, end: u32) -> u32 {",
                "\tword := keyword_value(h, &ecma_words, start, end)",
                "\treturn LEX_INVALID if word == NONE else word", "}", ""]
        return out

    def enum_map(self, m, d):
        p = self.p
        out = [("// " + c) for c in self.comments(d["node"].pre)]
        name = snake(m)
        members = p.enums[d["enum"]]
        value = {}
        for v in d["values"]:
            for w in v[2:]:
                value[w[1:-1]] = wat.enum_const(p, v[1]) if v[1].startswith("$") else v[1]
        default = wat.enum_const(p, d["default"]) if d["default"].startswith("$") else d["default"]
        out += [f"@(private = \"file\", rodata)", f"{name.upper()} := [{len(members)}]u8 {{"]
        for w, _, _ in members:
            val = value.get(w, default)
            val = val if val.isdigit() else f"u8({val})"
            out.append(f"\t{wat.enum_const(p, d['enum'] + '.' + w)} = {val},")
        out += ["}", "", f"{name}_of :: #force_inline proc(lex: u32) -> u32 {{", f"\treturn u32({name.upper()}[lex])", "}", ""]
        return out


class Func0:
    types = {}
    bools = set()
    name = ""


HELPERS = set("""byte_at load16 load32 load64 load128 store8 store16 store32 store64 store128 match_at pack32 pack64
in_set is_digit is_upper is_lower is_letter is_space is_blank is_newline is_hex splat bitmask leading_zeros trailing_zeros
count_ones rotate_left copy_bytes fill_bytes mem_zero keyword_group keyword_value lex_is emit emit_gap checkpoint_begin
checkpoint_save live_enter live_locals live_stack_used language_scope swap saved lang_root""".split())


def strip_parens(code):
    """The code outside every bracket."""
    out, depth = "", 0
    for c in code:
        if c in "([":
            depth += 1
        elif c in ")]":
            depth -= 1
        elif depth == 0:
            out += c
    return out


class Liveness:
    """Locals read before their next write; the same analysis as LocalLiveness in wat-tools."""

    def __init__(self):
        self.labels = {}

    def seq(self, nodes, after):
        live = after
        for n in reversed(list(nodes)):
            live = self.node(n, live)
        return live

    def node(self, n, after):
        if not isinstance(n, Node):
            return after
        h, rest = n.head, n[1:]
        if h in ("result", "param", "type", "local"):
            return after
        if h == "local.get":
            return after | {rest[0]}
        if h in ("local.set", "local.tee"):
            return self.seq(rest[1:], after - {rest[0]})
        if h in ("block", "loop", "if"):
            return self.structured(h, rest, after)
        if h == "br":
            return self.seq(rest[1:], self.labels[rest[0]])
        if h == "br_if":
            return self.seq(rest[1:], after | self.labels[rest[0]])
        if h == "byte-switch":
            joined = after
            for c in rest[1:]:
                joined = joined | self.seq([x for x in c[1:] if isinstance(x, Node)], after)
            return self.node(rest[0], joined)
        if h in ("return", "unreachable"):
            return self.seq(rest, self.labels.get("return", set()))
        return self.seq(rest, after)

    def structured(self, h, rest, after):
        label = None
        if rest and isinstance(rest[0], str):
            label, rest = rest[0], rest[1:]
        body = [c for c in rest if not (isinstance(c, Node) and c.head in ("result", "type", "param"))]
        outer = self.labels.get(label)
        if h == "loop":
            entry = set()
            while True:
                if label:
                    self.labels[label] = entry
                before = self.seq(body, after)
                if before <= entry:
                    break
                entry = entry | before
        else:
            if label:
                self.labels[label] = after
            if h == "block":
                before = self.seq(body, after)
            else:
                arms = [next((c for c in body if isinstance(c, Node) and c.head == w), None) for w in ("then", "else")]
                joined = set()
                for a in arms:
                    joined = joined | (after if a is None else self.seq(a[1:], after))
                before = self.seq([c for c in body if c is not arms[0] and c is not arms[1]], joined)
        if label:
            if outer is None:
                self.labels.pop(label, None)
            else:
                self.labels[label] = outer
        return before


UPSTREAM = {"common": "wat-tools/wat/common.wat", "sig": "wat-tools/wat/sig.wat", "input": "wat-tools/wat/input.wat"}


def render(program, module):
    path = UPSTREAM.get(module, f"highlights/src/{module}.wat")
    lines = [f"// Ported from pierre/packages/{path} (Apache-2.0)", "#+private", "package highlights", ""]
    lines += Translator(program).file(module)
    text = "\n".join(lines).rstrip() + "\n"
    return re.sub(r"\n{3,}", "\n\n", text)


def main():
    args = sys.argv[1:]
    stdout = "--stdout" in args
    names = [a for a in args if not a.startswith("--")]
    if not names:
        sys.exit(__doc__)
    program = wat.Program()
    for name in names:
        module = name if name in UPSTREAM or name in ("embed", "languages", "highlights") else "langs/" + name
        text = render(program, module)
        if stdout:
            sys.stdout.write(text)
        else:
            file = wat.lang_file(module) if module.startswith("langs/") else f"shared_{snake(name)}.odin"
            open(wat.OUT + file, "w").write(text)


if __name__ == "__main__":
    main()

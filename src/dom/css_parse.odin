// Stylesheet and selector parser: nesting, @layer, @media, @container, @supports, @keyframes, @font-face.
package dom

import "core:slice"
import "core:strings"

Combinator :: enum u8 { None, Descendant, Child, Adjacent, General }

@(private)
Simple_Kind :: enum u8 {
	Universal, Tag, Id, Class, Attr, State, Is, Where, Not, Has,
	Root, First_Child, Last_Child, Only_Child, First_Of_Type, Last_Of_Type, Nth_Child, Nth_Last_Child, Nth_Of_Type, Empty, Lang, Dir,
	Host, Never,
}
@(private)
Attr_Op :: enum u8 { Exists, Equals, Includes, Dash, Prefix, Suffix, Contains }

State_Bit :: enum u8 { Hover, Active, Focus, Focus_Visible, Focus_Within, Disabled, Checked, Placeholder_Shown, Drag_Over }
State :: bit_set[State_Bit; u16]

@(private)
Simple :: struct {
	name:   Atom,
	value:  Atom, // attribute value or language
	list:   []^Complex, // Is, Where, Not, Has, Host(arg)
	a, b:   i32, // nth: an+b
	has:    i32, // index in Document.has_selectors + 1, assigned at first use
	kind:   Simple_Kind,
	op:     Attr_Op,
	ci:     bool,
	negate: bool, // State: must not be set (:enabled)
	state:  State_Bit,
}
@(private)
Compound :: struct {
	simples: []Simple,
	comb:    Combinator, // relation to the compound on the left
}
@(private)
Pseudo :: enum u8 { None, Before, After, Placeholder, Selection, Scrollbar, Scrollbar_Thumb, Scrollbar_Track, Scrollbar_Corner, Highlight, Slotted, Marker, Unsupported }
@(private)
Complex :: struct {
	compounds:    []Compound, // left to right
	slotted:      []^Complex,
	spec:         u32, // id << 16 | class << 8 | tag
	pseudo:       Pseudo,
	pseudo_arg:   Atom, // ::highlight(name)
}

// A parsed selector list; owned by the cache it is stored in.
Selector :: struct { list: []^Complex, ok: bool }

@(private)
Cond_Kind :: enum u8 { Media, Container }
@(private)
Cond :: struct {
	kind:   Cond_Kind,
	parent: ^Cond,
	name:   Atom,
	query:  []Token,
}

@(private)
Rule :: struct {
	sel:   ^Complex,
	decls: []Decl,
	cond:  ^Cond,
	layer: Atom, // 0 = unlayered
}
@(private)
Keyframe :: struct { offset: f64, decls: []Decl, easing: Easing, has_easing: bool }
Keyframes :: struct { name: Atom, frames: []Keyframe }
Font_Face :: struct { family: string, url: string }

// A stylesheet: a list of independently parsed chunks, so that inserting a rule does not parse the others again.
Sheet :: struct {
	id:        u64,
	version:   u64, // changes with the content
	chunks:    [dynamic]^Sheet_Chunk,
	docs:      [dynamic]^Document, // documents using it
	disabled:  bool,
	media:     []Token, // <style media="...">
}
@(private)
Sheet_Chunk :: struct {
	rules:     [dynamic]Rule,
	keyframes: [dynamic]Keyframes,
	fonts:     [dynamic]Font_Face,
	layers:    [dynamic]Atom, // in order of first appearance
	text:      string,
}

@(private = "file")
Parser :: struct {
	sheet:  ^Sheet_Chunk,
	t:      []Token,
	i:      int,
	layer:  Atom,
}

@(private)
next_id: u64

@(private)
new_id :: proc() -> u64 {
	next_id += 1
	return next_id
}

// ---- selectors ----

@(private)
parse_selector_list :: proc(t: []Token, parents: []^Complex, relative := false) -> (out: []^Complex, ok: bool) {
	list := make([dynamic]^Complex, 0, 2, heap())
	for part in split_tokens(t, ',') {
		c := parse_complex(part, parents, relative)
		if c == nil do return nil, false
		append(&list, c)
	}
	return list[:], len(list) > 0
}

// Forgiving list for :is() and :where(): invalid entries are dropped.
@(private = "file")
parse_forgiving :: proc(t: []Token, parents: []^Complex) -> []^Complex {
	list := make([dynamic]^Complex, 0, 2, heap())
	for part in split_tokens(t, ',') do if c := parse_complex(part, parents, false); c != nil do append(&list, c)
	return list[:]
}

@(private = "file")
max_spec :: proc(list: []^Complex) -> (m: u32) {
	for c in list do m = max(m, c.spec)
	return
}

@(private = "file")
parse_complex :: proc(tokens: []Token, parents: []^Complex, relative: bool) -> ^Complex {
	t := tokens
	if len(t) == 0 do return nil
	c := new(Complex, heap())
	compounds := make([dynamic]Compound, 0, 4, heap())
	simples := make([dynamic]Simple, 0, 4, heap())
	comb := Combinator.None
	if relative do comb = .Descendant // relation to the anchor of :has()
	nested := false
	for x in t do if is_delim(x, '&') do nested = true
	// A nested rule without & is relative to its parent.
	if parents != nil && (!nested || t[0].kind == .Delim && (t[0].ch == '>' || t[0].ch == '+' || t[0].ch == '~')) {
		s := make([]Simple, 1, heap())
		s[0] = {kind = .Is, list = parents}
		c.spec += max_spec(parents)
		append(&compounds, Compound{s, .None})
		comb = .Descendant
	}
	i := 0
	flush :: proc(compounds: ^[dynamic]Compound, simples: ^[dynamic]Simple, comb: Combinator) {
		append(compounds, Compound{slice.clone(simples[:], heap()), comb})
		clear(simples)
	}
	pending := false
	for i < len(t) {
		x := t[i]
		if pending && x.ws && !(x.kind == .Delim && (x.ch == '>' || x.ch == '+' || x.ch == '~')) {
			flush(&compounds, &simples, comb)
			comb = .Descendant
			pending = false
		}
		if x.kind == .Delim && (x.ch == '>' || x.ch == '+' || x.ch == '~') {
			if pending do flush(&compounds, &simples, comb)
			pending = false
			comb = x.ch == '>' ? .Child : x.ch == '+' ? .Adjacent : .General
			i += 1
			continue
		}
		pending = true
		#partial switch x.kind {
		case .Ident:
			append(&simples, Simple{kind = .Tag, name = x.atom})
			c.spec += 1
			i += 1
		case .Hash:
			append(&simples, Simple{kind = .Id, name = x.atom})
			c.spec += 1 << 16
			i += 1
		case .Number: return nil
		case .Delim:
			switch x.ch {
			case '*':
				append(&simples, Simple{kind = .Universal})
				i += 1
			case '&':
				if parents == nil do append(&simples, Simple{kind = .Root})
				else {
					append(&simples, Simple{kind = .Is, list = parents})
					c.spec += max_spec(parents)
				}
				i += 1
			case '.':
				if i + 1 >= len(t) || t[i + 1].kind != .Ident do return nil
				append(&simples, Simple{kind = .Class, name = t[i + 1].atom})
				c.spec += 1 << 8
				i += 2
			case ':':
				i += 1
				if i >= len(t) do return nil
				double := false
				if is_delim(t[i], ':') {
					double = true
					i += 1
					if i >= len(t) do return nil
				}
				n := parse_pseudo(c, &simples, t[i:], double, parents)
				if n == 0 do return nil
				i += n
			case: return nil
			}
		case .Open:
			if x.ch != '[' do return nil
			end := group_end(t, i)
			s, ok := parse_attr(t[i + 1:max(end - 1, i + 1)])
			if !ok do return nil
			append(&simples, s)
			c.spec += 1 << 8
			i = end
		case: return nil
		}
	}
	if !pending && len(compounds) == 0 do return nil
	if !pending do return nil // trailing combinator
	flush(&compounds, &simples, comb)
	delete(simples)
	c.compounds = compounds[:]
	return c
}

@(private = "file")
parse_attr :: proc(t: []Token) -> (s: Simple, ok: bool) {
	if len(t) == 0 || t[0].kind != .Ident do return
	s.kind = .Attr
	s.name = t[0].atom
	if len(t) == 1 do return s, true
	i := 1
	if t[i].kind == .Delim && t[i].ch != '=' {
		switch t[i].ch {
		case '~': s.op = .Includes
		case '|': s.op = .Dash
		case '^': s.op = .Prefix
		case '$': s.op = .Suffix
		case '*': s.op = .Contains
		case: return
		}
		i += 1
	} else do s.op = .Equals
	if i >= len(t) || !is_delim(t[i], '=') do return
	i += 1
	if i >= len(t) do return
	#partial switch t[i].kind {
	case .Ident, .String: s.value = t[i].atom
	case .Number: s.value = atom(css_tokens_to_string(t[i:i + 1]))
	case: return
	}
	if i + 1 < len(t) do s.ci = atom_string(t[i + 1].atom) == "i"
	return s, true
}

@(private = "file")
parse_nth :: proc(t: []Token) -> (a, b: i32, ok: bool) {
	if len(t) == 0 do return
	// Work on text: "2n+1", "odd", "-n + 3" tokenize in many ways.
	s, _ := strings.remove_all(css_tokens_to_string(t), " ", context.temp_allocator)
	switch s {
	case "odd": return 2, 1, true
	case "even": return 2, 0, true
	}
	n := strings.index_byte(s, 'n')
	num :: proc(str: string) -> (v: i32, good: bool) {
		if str == "" || str == "+" do return 1, true
		if str == "-" do return -1, true
		sign: i32 = 1
		x := str
		if x[0] == '+' do x = x[1:]
		else if x[0] == '-' {
			sign = -1
			x = x[1:]
		}
		if len(x) == 0 do return
		for i in 0 ..< len(x) {
			if x[i] < '0' || x[i] > '9' do return
			v = v * 10 + i32(x[i] - '0')
		}
		return v * sign, true
	}
	if n < 0 {
		b, ok = num(s)
		return 0, b, ok
	}
	a = num(s[:n]) or_return
	if n + 1 < len(s) do b = num(s[n + 1:]) or_return
	return a, b, true
}

// `t` starts after the colons. Returns the number of tokens used, 0 on error.
@(private = "file")
parse_pseudo :: proc(c: ^Complex, simples: ^[dynamic]Simple, t: []Token, double: bool, parents: []^Complex) -> int {
	name := atom_string(atom_lower(t[0].atom))
	n := group_end_or_one(t)
	args := t[0].kind == .Function ? group_args(t, 0) : nil
	if double || name == "before" || name == "after" || name == "placeholder" {
		c.spec += 1
		switch name {
		case "before": c.pseudo = .Before
		case "after": c.pseudo = .After
		case "placeholder", "-webkit-input-placeholder", "-moz-placeholder": c.pseudo = .Placeholder
		case "selection": c.pseudo = .Selection
		case "marker": c.pseudo = .Marker
		case "-webkit-scrollbar": c.pseudo = .Scrollbar
		case "-webkit-scrollbar-thumb": c.pseudo = .Scrollbar_Thumb
		case "-webkit-scrollbar-track": c.pseudo = .Scrollbar_Track
		case "-webkit-scrollbar-corner": c.pseudo = .Scrollbar_Corner
		case "highlight":
			c.pseudo = .Highlight
			if len(args) == 0 do return 0
			c.pseudo_arg = args[0].atom
		case "slotted":
			c.pseudo = .Slotted
			c.slotted = parse_forgiving(args, parents)
			c.spec += max_spec(c.slotted)
		case: c.pseudo = .Unsupported
		}
		return n
	}
	s: Simple
	state :: proc(s: ^Simple, b: State_Bit, negate := false) {
		s.kind = .State
		s.state = b
		s.negate = negate
	}
	spec: u32 = 1 << 8
	switch name {
	case "hover": state(&s, .Hover)
	case "active": state(&s, .Active)
	case "focus": state(&s, .Focus)
	case "focus-visible": state(&s, .Focus_Visible)
	case "focus-within": state(&s, .Focus_Within)
	case "disabled": state(&s, .Disabled)
	case "enabled": state(&s, .Disabled, true)
	case "checked": state(&s, .Checked)
	case "placeholder-shown": state(&s, .Placeholder_Shown)
	case "root": s.kind = .Root
	case "first-child": s.kind = .First_Child
	case "last-child": s.kind = .Last_Child
	case "only-child": s.kind = .Only_Child
	case "first-of-type": s.kind = .First_Of_Type
	case "last-of-type": s.kind = .Last_Of_Type
	case "empty": s.kind = .Empty
	case "link", "any-link":
		s = {kind = .Attr, name = atom("href")}
	case "visited", "target", "fullscreen", "popover-open", "defined", "autofill", "-webkit-autofill", "indeterminate":
		s.kind = .Never
	case "nth-child", "nth-last-child", "nth-of-type":
		s.kind = name == "nth-child" ? .Nth_Child : name == "nth-of-type" ? .Nth_Of_Type : .Nth_Last_Child
		a, b, ok := parse_nth(args)
		if !ok do return 0
		s.a, s.b = a, b
	case "is", "-webkit-any", "matches", "where":
		s.kind = name == "where" ? .Where : .Is
		s.list = parse_forgiving(args, parents)
		spec = name == "where" ? 0 : max_spec(s.list)
	case "not":
		s.kind = .Not
		ok: bool
		s.list, ok = parse_selector_list(args, parents_for_args(args, parents))
		if !ok do return 0
		spec = max_spec(s.list)
	case "has":
		s.kind = .Has
		ok: bool
		s.list, ok = parse_selector_list(args, nil, true)
		if !ok do return 0
		spec = max_spec(s.list)
	case "host":
		s.kind = .Host
		if args != nil {
			s.list = parse_forgiving(args, nil)
			spec += max_spec(s.list)
		}
	case "host-context":
		s.kind = .Host
	case "lang":
		s.kind = .Lang
		if len(args) > 0 do s.value = args[0].atom
	case "dir":
		s.kind = .Dir
		if len(args) > 0 do s.value = args[0].atom
	case: return 0
	}
	c.spec += spec
	append(simples, s)
	return n
}

// Inside functional pseudo-classes a parent is only involved when & is written.
@(private = "file")
parents_for_args :: proc(args: []Token, parents: []^Complex) -> []^Complex {
	for x in args do if is_delim(x, '&') do return parents
	return nil
}

@(private = "file")
group_end_or_one :: proc(t: []Token) -> int {return t[0].kind == .Function ? group_end(t, 0) : 1}

// ---- sheets ----

// Parses a stylesheet. Add it with add_sheet; free with sheet_destroy (removes it from its documents).
sheet_create :: proc(css: string) -> ^Sheet {
	props_init()
	s := new(Sheet, heap())
	s.id = new_id()
	s.version = s.id
	s.chunks.allocator = heap()
	s.docs.allocator = heap()
	append(&s.chunks, chunk_create(css))
	return s
}

@(private = "file")
chunk_create :: proc(css: string) -> ^Sheet_Chunk {
	c := new(Sheet_Chunk, heap())
	c.rules.allocator = heap()
	c.keyframes.allocator = heap()
	c.fonts.allocator = heap()
	c.layers.allocator = heap()
	c.text = strings.clone(css, heap())
	p := Parser{sheet = c, t = css_tokenize(css)}
	parse_rules(&p, nil, nil)
	return c
}

// Selectors, declarations and conditions are shared between rules and may still be referenced by computed styles;
// like interned values they are not freed (docs/gaps/dom.md).
@(private = "file")
chunk_destroy :: proc(c: ^Sheet_Chunk) {
	delete(c.rules)
	delete(c.keyframes)
	delete(c.fonts)
	delete(c.layers)
	delete(c.text, heap())
	free(c, heap())
}

@(private = "file")
add_layer :: proc(s: ^Sheet_Chunk, name: Atom) {
	if !slice.contains(s.layers[:], name) do append(&s.layers, name)
}

@(private = "file")
layer_join :: proc(outer: Atom, t: []Token) -> Atom {
	inner := css_tokens_to_string(t)
	if inner == "" do inner = "<anonymous>"
	if outer == 0 do return atom(inner)
	return atom(strings.concatenate({atom_string(outer), ".", inner}, context.temp_allocator))
}

@(private = "file")
supports :: proc(t: []Token) -> bool {
	if len(t) == 0 do return true
	if t[0].kind == .Ident && atom_string(t[0].atom) == "not" do return !supports(t[1:])
	i := 0
	result := true
	op: u8 = 'a'
	for i < len(t) {
		if t[i].kind == .Ident {
			op = atom_string(t[i].atom) == "or" ? 'o' : 'a'
			i += 1
			continue
		}
		end := t[i].kind == .Open || t[i].kind == .Function ? group_end(t, i) : i + 1
		v := true
		if t[i].kind == .Function {
			v = atom_string(t[i].atom) == "selector"
		} else {
			inner := group_args(t, i)
			if len(inner) > 1 && is_delim(inner[1], ':') {
				name := atom_string(inner[0].atom)
				switch {
				case strings.has_prefix(name, "-moz-"), name == "-webkit-touch-callout", name == "anchor-name", name == "corner-shape": v = false
				case: v = strings.has_prefix(name, "--") || prop_from_atom(inner[0].atom) != .None
				}
			} else do v = supports(inner)
		}
		result = op == 'a' ? result && v : result || v
		i = end
	}
	return result
}

// Parses rules until the end of the input or a closing brace. `parents` is nil at the top level.
@(private = "file")
parse_rules :: proc(p: ^Parser, parents: []^Complex, cond: ^Cond) {
	decls := make([dynamic]Decl, 0, 8, heap())
	flush :: proc(p: ^Parser, parents: []^Complex, cond: ^Cond, decls: ^[dynamic]Decl) {
		if len(decls) == 0 do return
		list := slice.clone(decls[:], heap())
		for c in parents do append(&p.sheet.rules, Rule{c, list, cond, p.layer})
		clear(decls)
	}
	defer delete(decls)
	for p.i < len(p.t) {
		t := p.t[p.i]
		if t.kind == .Close && t.ch == '}' do break
		if is_delim(t, ';') || t.kind == .Close {
			p.i += 1
			continue
		}
		// Find the end of the prelude.
		k := p.i
		for k < len(p.t) && !is_delim(p.t[k], ';') && p.t[k].kind != .Close {
			if p.t[k].kind == .Open && p.t[k].ch == '{' {
				// `--x: {}` stays a declaration.
				if t.kind == .Ident && len(atom_string(t.atom)) > 2 && atom_string(t.atom)[:2] == "--" {
					k = group_end(p.t, k)
					continue
				}
				break
			}
			k = p.t[k].kind == .Function || p.t[k].kind == .Open ? group_end(p.t, k) : k + 1
		}
		prelude := p.t[p.i:k]
		has_block := k < len(p.t) && p.t[k].kind == .Open
		if t.kind == .At {
			flush(p, parents, cond, &decls)
			p.i = k
			parse_at(p, prelude, has_block, parents, cond)
			continue
		}
		if !has_block {
			if parents != nil {
				if d, ok := make_decl(prelude, heap()); ok do append(&decls, d)
			}
			p.i = k
			if p.i < len(p.t) && is_delim(p.t[p.i], ';') do p.i += 1
			else if p.i == k && len(prelude) == 0 do p.i += 1
			continue
		}
		flush(p, parents, cond, &decls)
		p.i = k + 1
		list, ok := parse_selector_list(prelude, parents)
		if !ok {
			p.i = group_end(p.t, k)
			continue
		}
		parse_rules(p, list, cond)
		if p.i < len(p.t) do p.i += 1
	}
	flush(p, parents, cond, &decls)
}

@(private = "file")
parse_at :: proc(p: ^Parser, prelude: []Token, has_block: bool, parents: []^Complex, cond: ^Cond) {
	block := p.i
	end := has_block ? group_end(p.t, block) : min(block + 1, len(p.t))
	query := prelude[1:]
	inner :: proc(p: ^Parser, block: int, parents: []^Complex, cond: ^Cond) {
		p.i = block + 1
		parse_rules(p, parents, cond)
	}
	switch atom_string(atom_lower(prelude[0].atom)) {
	case "media":
		if has_block {
			c := new(Cond, heap())
			c^ = {kind = .Media, parent = cond, query = slice.clone(query, heap())}
			inner(p, block, parents, c)
		}
	case "container":
		if has_block {
			c := new(Cond, heap())
			c^ = {kind = .Container, parent = cond}
			q := query
			if len(q) > 0 && q[0].kind == .Ident && atom_string(q[0].atom) != "not" {
				c.name = q[0].atom
				q = q[1:]
			}
			c.query = slice.clone(q, heap())
			inner(p, block, parents, c)
		}
	case "supports": if has_block && supports(query) do inner(p, block, parents, cond)
	case "layer":
		saved := p.layer
		if has_block {
			p.layer = layer_join(saved, query)
			add_layer(p.sheet, p.layer)
			inner(p, block, parents, cond)
			p.layer = saved
		} else {
			for part in split_tokens(query, ',') do add_layer(p.sheet, layer_join(saved, part))
		}
	case "starting-style", "scope": // entry transitions use dom.animate
	case "font-face":
		if has_block {
			f: Font_Face
			body := group_args(p.t, block)
			for d in split_tokens(body, ';') {
				if len(d) < 3 do continue
				switch atom_string(d[0].atom) {
				case "font-family": f.family = atom_string(d[2].atom)
				case "src": for x in d do if x.kind == .Url && f.url == "" do f.url = atom_string(x.atom)
				}
			}
			append(&p.sheet.fonts, f)
		}
	case "keyframes", "-webkit-keyframes":
		if has_block && len(query) > 0 do append(&p.sheet.keyframes, parse_keyframes(query[0].atom, group_args(p.t, block)))
	}
	p.i = end
}

@(private = "file")
parse_keyframes :: proc(name: Atom, t: []Token) -> Keyframes {
	frames := make([dynamic]Keyframe, 0, 4, heap())
	i := 0
	for i < len(t) {
		k := i
		for k < len(t) && t[k].kind != .Open do k += 1
		if k >= len(t) do break
		end := group_end(t, k)
		decls := make([dynamic]Decl, 0, 4, heap())
		f: Keyframe
		for d in split_tokens(group_args(t, k), ';') {
			if len(d) > 2 && atom_string(d[0].atom) == "animation-timing-function" {
				f.easing = easing_parse(css_tokens_to_string(d[2:]))
				f.has_easing = true
				continue
			}
			if decl, ok := make_decl(d, heap()); ok do append(&decls, decl)
		}
		f.decls = decls[:]
		for sel in split_tokens(t[i:k], ',') {
			if len(sel) == 0 do continue
			switch {
			case sel[0].kind == .Number: f.offset = sel[0].num / 100
			case atom_string(sel[0].atom) == "to": f.offset = 1
			case: f.offset = 0
			}
			append(&frames, f)
		}
		i = end
	}
	slice.stable_sort_by(frames[:], proc(a, b: Keyframe) -> bool {return a.offset < b.offset})
	return {name, frames[:]}
}

@(private)
sheet_changed :: proc(s: ^Sheet) {
	s.version = new_id()
	for d in s.docs do document_sheets_changed(d)
}

// Replaces the whole content, like style.textContent = css.
sheet_set_text :: proc(s: ^Sheet, css: string) {
	if len(s.chunks) == 1 && s.chunks[0].text == css do return
	for c in s.chunks do chunk_destroy(c)
	clear(&s.chunks)
	append(&s.chunks, chunk_create(css))
	sheet_changed(s)
}

// Inserts rules before the index-th chunk (0 = first, like insertRule(css, 0)). The initial text is one chunk.
sheet_insert_rule :: proc(s: ^Sheet, css: string, index := 0) {
	inject_at(&s.chunks, clamp(index, 0, len(s.chunks)), chunk_create(css))
	sheet_changed(s)
}

// Deletes the index-th chunk.
sheet_delete_rule :: proc(s: ^Sheet, index: int) {
	if index < 0 || index >= len(s.chunks) do return
	chunk_destroy(s.chunks[index])
	ordered_remove(&s.chunks, index)
	sheet_changed(s)
}

// Number of chunks, and the text of each (borrowed until the sheet changes).
sheet_rule_count :: proc(s: ^Sheet) -> int {return len(s.chunks)}
sheet_rule_text :: proc(s: ^Sheet, index: int) -> string {return s.chunks[index].text}

sheet_set_disabled :: proc(s: ^Sheet, disabled: bool) {
	if s.disabled == disabled do return
	s.disabled = disabled
	sheet_changed(s)
}

sheet_set_media :: proc(s: ^Sheet, media: string) {
	delete(s.media, heap())
	s.media = css_tokenize(media, heap())
	sheet_changed(s)
}

sheet_destroy :: proc(s: ^Sheet) {
	if s == nil do return
	for len(s.docs) > 0 do document_forget_sheet(s.docs[len(s.docs) - 1], s)
	for c in s.chunks do chunk_destroy(c)
	delete(s.chunks)
	delete(s.docs)
	delete(s.media, heap())
	free(s, heap())
}

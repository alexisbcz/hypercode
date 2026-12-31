// Rule sets, selector matching, media and container queries, and invalidation on DOM changes.
package dom

import "core:slice"
import "core:strings"

// Index and feature keys: kind in the top byte, payload below.
@(private = "file")
Key_Kind :: enum u64 { Id = 1, Class, Tag, Attr, Attr_Value, State, Has }
@(private = "file")
key_make :: proc(k: Key_Kind, payload: u64) -> u64 {return u64(k) << 56 | payload & 0x00ff_ffff_ffff_ffff}
@(private = "file")
key_attr_value :: proc(name: Atom, value_hash: u64) -> u64 {return key_make(.Attr_Value, hash_mix(value_hash, u64(name)))}

@(private)
Entry :: struct { rule: ^Rule, key, important_key: u64 }

// What to restyle when a feature (class, id, attribute, state) of an element changes.
@(private)
Inval :: struct {
	self, all, sibling, sibling_deep, has: bool,
	desc: [dynamic]u64, // keys of affected descendants
}

// Index over the sheets of one document or shadow root; shared by roots with the same sheets.
@(private)
Rule_Set :: struct {
	hash:       u64,
	refs:       i32,
	entries:    []Entry,
	index:      map[u64][dynamic]^Entry,
	universal:  [dynamic]^Entry,
	host:       [dynamic]^Entry,
	slotted:    [dynamic]^Entry,
	inval:      map[u64]Inval,
	has_keys:   map[u64]bool, // features inside :has()
	has_any:    bool, // :has() with arguments that no key describes
	has_adjacent, has_general: bool,
	medias:     [dynamic]Media_Result,
	container:  bool,
}
@(private = "file")
Media_Result :: struct { cond: ^Cond, sheet_media: []Token, value: bool }

@(private)
Matched :: struct { entry: ^Entry, key: u64 }
@(private)
Match_List :: struct { items: []Matched, hash: u64, refs: i32 }

// ---- building ----

@(private = "file")
compound_is_host :: proc(c: Compound) -> bool {
	for s in c.simples {
		if s.kind == .Host do return true
		if s.kind == .Is || s.kind == .Where do for x in s.list do if compound_is_host(x.compounds[len(x.compounds) - 1]) do return true
	}
	return false
}

// Keys of which at least one is present on every element matching `c`. False when there are none.
@(private = "file")
compound_keys :: proc(c: Compound, out: ^[dynamic]u64) -> bool {
	best: u64
	rank := 0
	take :: proc(best: ^u64, rank: ^int, k: u64, r: int) {if r > rank^ {best^, rank^ = k, r}}
	for s in c.simples do #partial switch s.kind {
	case .Id: take(&best, &rank, key_make(.Id, u64(s.name)), 5)
	case .Class: take(&best, &rank, key_make(.Class, u64(s.name)), 4)
	case .Attr:
		if s.op == .Equals && !s.ci && s.name != attr_class && s.name != attr_id && s.name != attr_style {
			take(&best, &rank, key_attr_value(s.name, hash_string(atom_string(s.value))), 3)
		} else do take(&best, &rank, key_make(.Attr, u64(s.name)), 2)
	case .Tag: take(&best, &rank, key_make(.Tag, u64(s.name)), 1)
	}
	if rank >= 2 {
		append(out, best)
		return true
	}
	next_simple: for s in c.simples do if (s.kind == .Is || s.kind == .Where) && len(s.list) > 0 {
		n := len(out)
		for x in s.list do if !compound_keys(x.compounds[len(x.compounds) - 1], out) {
			resize(out, n)
			continue next_simple
		}
		return true
	}
	if rank > 0 do append(out, best)
	return rank > 0
}

@(private = "file")
Path :: struct { down, side: bool }

@(private = "file")
Feature_Walk :: struct { doc: ^Document, rs: ^Rule_Set, target: []u64, target_ok: bool }

@(private = "file")
feature_add :: proc(w: ^Feature_Walk, key: u64, p: Path) {
	v, found := &w.rs.inval[key]
	if !found {
		w.rs.inval[key] = Inval{desc = make([dynamic]u64, 0, 2, heap())}
		v = &w.rs.inval[key]
	}
	switch {
	case p.side:
		v.sibling = true
		if p.down do v.sibling_deep = true
	case p.down:
		if !w.target_ok do v.all = true
		else do for k in w.target do if !slice.contains(v.desc[:], k) do append(&v.desc, k)
	case: v.self = true
	}
}

@(private = "file")
feature_walk :: proc(w: ^Feature_Walk, c: ^Complex, outer: Path) {
	p := outer
	#reverse for comp in c.compounds {
		for s in comp.simples {
			key: u64
			#partial switch s.kind {
			case .Id: key = key_make(.Id, u64(s.name))
			case .Class: key = key_make(.Class, u64(s.name))
			case .Attr: key = key_make(.Attr, u64(s.name))
			case .State: key = key_make(.State, u64(s.state))
			case .Is, .Where, .Not, .Host: for x in s.list do feature_walk(w, x, p)
			case .Has:
				idx := has_index(w.doc, s.list)
				feature_add(w, key_make(.Has, u64(idx)), p)
				for x in s.list do has_walk(w, x)
			}
			if key != 0 do feature_add(w, key, p)
		}
		switch comp.comb {
		case .None:
		case .Descendant, .Child: p.down = true
		case .Adjacent, .General: p.side = true
		}
	}
	for x in c.slotted do feature_walk(w, x, outer)
}

// Registers what can flip a :has() result.
@(private = "file")
has_walk :: proc(w: ^Feature_Walk, c: ^Complex) {
	for comp, i in c.compounds {
		if i == 0 && comp.comb == .Adjacent do w.rs.has_adjacent = true
		if i == 0 && comp.comb == .General do w.rs.has_general = true
		keyed := false
		for s in comp.simples {
			key: u64
			#partial switch s.kind {
			case .Id: key = key_make(.Id, u64(s.name))
			case .Class: key = key_make(.Class, u64(s.name))
			case .Attr: key = key_make(.Attr, u64(s.name))
			case .Tag: key = key_make(.Tag, u64(s.name))
			case .State: key = key_make(.State, u64(s.state))
			case .Is, .Where, .Not:
				for x in s.list do has_walk(w, x)
				if s.kind != .Not do keyed = true
			}
			if key == 0 do continue
			keyed = true
			w.rs.has_keys[key] = true
			v, found := &w.rs.inval[key]
			if !found {
				w.rs.inval[key] = Inval{desc = make([dynamic]u64, 0, 0, heap())}
				v = &w.rs.inval[key]
			}
			v.has = true
		}
		if !keyed do w.rs.has_any = true
	}
}

// Stable number of a :has() argument list, for the memo bits on nodes.
@(private = "file")
has_index :: proc(doc: ^Document, list: []^Complex) -> int {
	for l, i in doc.has_lists do if raw_data(l) == raw_data(list) do return i
	append(&doc.has_lists, list)
	return len(doc.has_lists) - 1
}

@(private)
rule_set_build :: proc(doc: ^Document, sheets: []^Sheet) -> ^Rule_Set {
	h: u64 = 0xcbf29ce484222325
	for s in sheets do h = hash_mix(h, s.version)
	if rs, ok := doc.rule_sets[h]; ok {
		rs.refs += 1
		return rs
	}
	rs := new(Rule_Set, heap())
	rs.hash = h
	rs.refs = 1
	rs.index = make(map[u64][dynamic]^Entry, 256, heap())
	rs.inval = make(map[u64]Inval, 256, heap())
	rs.has_keys = make(map[u64]bool, 16, heap())
	rs.universal.allocator = heap()
	rs.host.allocator = heap()
	rs.slotted.allocator = heap()
	rs.medias.allocator = heap()
	layers := make([dynamic]Atom, 0, 16, context.temp_allocator)
	total := 0
	for s in sheets do if !s.disabled do for ch in s.chunks {
		total += len(ch.rules)
		for l in ch.layers do if !slice.contains(layers[:], l) do append(&layers, l)
	}
	rs.entries = make([]Entry, total, heap())
	i := 0
	keys := make([dynamic]u64, 0, 8, context.temp_allocator)
	for s in sheets do if !s.disabled && sheet_media_matches(doc, rs, s) do for ch in s.chunks do for &r in ch.rules {
		if r.sel.pseudo == .Unsupported do continue
		layer: u64 = 0xfff
		if r.layer != 0 do layer = u64(slice.linear_search(layers[:], r.layer) or_else 0)
		e := &rs.entries[i]
		e.rule = &r
		spec := u64(r.sel.spec & 0xffffff)
		e.key = layer << 50 | spec << 26 | u64(i)
		e.important_key = (0xfff - layer) << 50 | spec << 26 | u64(i)
		i += 1
		for c := r.cond; c != nil; c = c.parent {
			if c.kind == .Container do rs.container = true
			else do media_result(doc, rs, c)
		}
		last := r.sel.compounds[len(r.sel.compounds) - 1]
		clear(&keys)
		keyed := compound_keys(last, &keys)
		w := Feature_Walk{doc, rs, keys[:], keyed && r.sel.pseudo != .Slotted}
		feature_walk(&w, r.sel, {})
		switch {
		case r.sel.pseudo == .Slotted: append(&rs.slotted, e)
		case compound_is_host(last): append(&rs.host, e)
		case !keyed: append(&rs.universal, e)
		case:
			for k in keys {
				if k not_in rs.index do rs.index[k] = make([dynamic]^Entry, 0, 1, heap())
				b := &rs.index[k]
				if len(b) == 0 || b[len(b) - 1] != e do append(b, e)
			}
		}
	}
	doc.rule_sets[h] = rs
	return rs
}

@(private)
rule_set_release :: proc(doc: ^Document, rs: ^Rule_Set) {
	rs.refs -= 1
	if rs.refs > 0 do return
	delete_key(&doc.rule_sets, rs.hash)
	// Cached styles point into the entries.
	style_cache_clear(doc)
	append(&doc.dead_rule_sets, rs)
}

// Frees rule sets once no computed style can refer to them.
@(private)
rule_sets_sweep :: proc(doc: ^Document) {
	for rs in doc.dead_rule_sets do rule_set_free(rs)
	clear(&doc.dead_rule_sets)
}

@(private)
rule_set_free :: proc(rs: ^Rule_Set) {
	delete(rs.entries, heap())
	for _, b in rs.index do delete(b)
	delete(rs.index)
	for _, v in rs.inval do delete(v.desc)
	delete(rs.inval)
	delete(rs.has_keys)
	delete(rs.universal)
	delete(rs.host)
	delete(rs.slotted)
	delete(rs.medias)
	free(rs, heap())
}

// ---- queries ----

@(private = "file")
Query_Env :: struct { w, h, em: f64, doc: ^Document, container: bool }

@(private = "file")
query_length :: proc(env: ^Query_Env, t: Token) -> f64 {
	#partial switch t.unit {
	case .Em, .Rem: return t.num * env.em
	case .Ch, .Ex: return t.num * env.em / 2
	case .Pt: return t.num * 96 / 72
	case .Cm: return t.num * 96 / 2.54
	case .In: return t.num * 96
	}
	return t.num
}

@(private = "file")
feature_value :: proc(env: ^Query_Env, name: string) -> (v: f64, ok: bool) {
	switch name {
	case "width", "inline-size": return env.w, true
	case "height", "block-size": return env.h, true
	case "aspect-ratio": return env.h > 0 ? env.w / env.h : 0, true
	case "resolution", "-webkit-device-pixel-ratio", "device-pixel-ratio": return f64(env.doc.scale), true
	}
	return
}

@(private = "file")
query_feature :: proc(env: ^Query_Env, t: []Token) -> bool {
	if len(t) == 0 do return false
	if t[0].kind == .Open || t[0].kind == .Ident && atom_string(t[0].atom) == "not" && len(t) > 1 do return query_eval(env, t)
	doc := env.doc
	if len(t) > 2 && t[0].kind == .Ident && is_delim(t[1], ':') {
		name := atom_string(t[0].atom)
		value := t[2].kind == .Ident ? atom_string(t[2].atom) : ""
		switch name {
		case "prefers-color-scheme": return (value == "dark") == doc.dark
		case "prefers-reduced-motion": return (value == "reduce") == doc.reduced_motion
		case "prefers-contrast": return (value == "more") == doc.high_contrast
		case "prefers-reduced-transparency": return value == "no-preference"
		case "forced-colors": return value == "none"
		case "pointer", "any-pointer": return value == "fine"
		case "hover", "any-hover": return value == "hover"
		case "orientation": return (value == "landscape") == (env.w >= env.h)
		case "display-mode": return value == "standalone"
		}
		op: u8 = '='
		if strings.has_prefix(name, "min-") do op, name = '>', name[4:]
		else if strings.has_prefix(name, "max-") do op, name = '<', name[4:]
		v, ok := feature_value(env, name)
		if !ok do return false
		want := query_length(env, t[2])
		switch op {
		case '>': return v >= want
		case '<': return v <= want
		}
		return v == want
	}
	if len(t) == 1 {
		v, ok := feature_value(env, atom_string(t[0].atom))
		return ok ? v != 0 : false
	}
	// Range syntax: a < width <= b
	operand :: proc(env: ^Query_Env, t: Token) -> f64 {
		if t.kind == .Ident {
			v, _ := feature_value(env, atom_string(t.atom))
			return v
		}
		return query_length(env, t)
	}
	left := operand(env, t[0])
	i := 1
	for i < len(t) {
		if t[i].kind != .Delim do return false
		op := t[i].ch
		eq := op == '='
		i += 1
		if i < len(t) && is_delim(t[i], '=') {
			eq = true
			i += 1
		}
		if i >= len(t) do return false
		right := operand(env, t[i])
		i += 1
		pass := eq && left == right || op == '<' && left < right || op == '>' && left > right
		if !pass do return false
		left = right
	}
	return true
}

@(private = "file")
query_eval :: proc(env: ^Query_Env, t: []Token) -> bool {
	if len(t) == 0 do return true
	result := true
	op: u8 = 'a'
	negate := false
	i := 0
	for i < len(t) {
		v: bool
		if t[i].kind == .Ident {
			switch atom_string(atom_lower(t[i].atom)) {
			case "and": op = 'a'; i += 1; continue
			case "or": op = 'o'; i += 1; continue
			case "not": negate = true; i += 1; continue
			case "only": i += 1; continue
			case "screen", "all": v = true
			case: v = false
			}
			i += 1
		} else if t[i].kind == .Open {
			v = query_feature(env, group_args(t, i))
			i = group_end(t, i)
		} else do return false
		if negate {
			v = !v
			negate = false
		}
		result = op == 'a' ? result && v : result || v
	}
	return result
}

@(private)
media_matches :: proc(doc: ^Document, query: []Token) -> bool {
	env := Query_Env{w = doc.width, h = doc.height, em = 16, doc = doc}
	if len(query) == 0 do return true
	for part in split_tokens(query, ',') do if query_eval(&env, part) do return true
	return false
}

// window.matchMedia(query).matches
match_media :: proc(doc: ^Document, query: string) -> bool {return media_matches(doc, css_tokenize(query))}

@(private = "file")
media_result :: proc(doc: ^Document, rs: ^Rule_Set, c: ^Cond) -> bool {
	for m in rs.medias do if m.cond == c do return m.value
	v := media_matches(doc, c.query)
	append(&rs.medias, Media_Result{cond = c, value = v})
	return v
}

@(private = "file")
sheet_media_matches :: proc(doc: ^Document, rs: ^Rule_Set, s: ^Sheet) -> bool {
	if len(s.media) == 0 do return true
	v := media_matches(doc, s.media)
	append(&rs.medias, Media_Result{sheet_media = s.media, value = v})
	return v
}

// After a viewport or appearance change: true when any @media result differs. Results are updated in place.
@(private)
media_refresh :: proc(doc: ^Document) -> (changed, rebuild: bool) {
	for _, rs in doc.rule_sets do for &m in rs.medias {
		v := media_matches(doc, m.cond != nil ? m.cond.query : m.sheet_media)
		if v == m.value do continue
		m.value = v
		changed = true
		if m.cond == nil do rebuild = true
	}
	return
}

// Nearest ancestor query container.
@(private)
find_container :: proc(n: ^Node, name: Atom, need_height: bool) -> ^Node {
	for p := flat_parent(n); p != nil; p = flat_parent(p) {
		s := p.style
		if s == nil || s.container_type == .Normal do continue
		if name != 0 && s.container_name != name do continue
		if need_height && s.container_type != .Size do continue
		return p
	}
	return nil
}

@(private = "file")
container_matches :: proc(m: ^Matcher, n: ^Node, c: ^Cond) -> bool {
	m.used_container = true
	p := find_container(n, c.name, false)
	if p == nil || p.rare == nil || p.rare.container_w < 0 do return false
	env := Query_Env{w = p.rare.container_w, h = p.rare.container_h, em = f64(p.style.font_size), doc = m.doc, container = true}
	return query_eval(&env, c.query)
}

// Content size of the query container for cqw/cqh units, or the viewport.
@(private)
container_basis :: proc(doc: ^Document, n: ^Node, height: bool) -> f64 {
	p := n == nil ? nil : find_container(n, 0, height)
	if p == nil || p.rare == nil do return height ? doc.height : doc.width
	return max(0, height ? p.rare.container_h : p.rare.container_w)
}

// ---- matching ----

@(private)
Matcher :: struct {
	doc:            ^Document,
	used_container: bool,
	query:          bool, // DOM query: do not record dependencies
	anchor:         ^Node, // of :has()
}

@(private = "file")
sel_parent :: proc(n: ^Node) -> ^Node {
	p := n.parent
	if p == nil || p.kind == .Element || p.kind == .Shadow_Root do return p
	return nil
}

@(private = "file")
dep :: proc(m: ^Matcher, n: ^Node, f: Node_Flags) {
	if !m.query && n.parent != nil do n.parent.flags += f
}

@(private)
match_complex :: proc(m: ^Matcher, n: ^Node, c: ^Complex) -> bool {
	return match_from(m, n, c, len(c.compounds) - 1, true)
}

@(private = "file")
match_from :: proc(m: ^Matcher, n: ^Node, c: ^Complex, i: int, subject: bool) -> bool {
	comp := &c.compounds[i]
	if !match_compound(m, n, comp) do return false
	if i == 0 {
		if comp.comb == .None || m.anchor == nil do return true
		// Relative selector: this compound must relate to the anchor.
		switch comp.comb {
		case .None: return true
		case .Descendant:
			for p := sel_parent(n); p != nil; p = sel_parent(p) do if p == m.anchor do return true
		case .Child: return sel_parent(n) == m.anchor
		case .Adjacent: return previous_element(n) == m.anchor
		case .General: for p := previous_element(n); p != nil; p = previous_element(p) do if p == m.anchor do return true
		}
		return false
	}
	switch comp.comb {
	case .None: return true
	case .Descendant: for p := sel_parent(n); p != nil; p = sel_parent(p) do if match_from(m, p, c, i - 1, false) do return true
	case .Child:
		p := sel_parent(n)
		return p != nil && match_from(m, p, c, i - 1, false)
	case .Adjacent:
		dep(m, n, subject ? {.Dep_Adjacent} : {.Dep_Adjacent, .Dep_Deep})
		p := previous_element(n)
		return p != nil && match_from(m, p, c, i - 1, subject)
	case .General:
		dep(m, n, subject ? {.Dep_General} : {.Dep_General, .Dep_Deep})
		for p := previous_element(n); p != nil; p = previous_element(p) do if match_from(m, p, c, i - 1, subject) do return true
	}
	return false
}

@(private = "file")
any_match :: proc(m: ^Matcher, n: ^Node, list: []^Complex) -> bool {
	for c in list do if match_complex(m, n, c) do return true
	return false
}

@(private = "file")
attr_matches :: proc(n: ^Node, s: ^Simple) -> bool {
	v, ok := get_attribute_atom(n, s.name)
	if !ok do return false
	want := atom_string(s.value)
	if s.ci {
		v = strings.to_lower(v, context.temp_allocator)
		want = strings.to_lower(want, context.temp_allocator)
	}
	switch s.op {
	case .Exists: return true
	case .Equals: return v == want
	case .Prefix: return want != "" && strings.has_prefix(v, want)
	case .Suffix: return want != "" && strings.has_suffix(v, want)
	case .Contains: return want != "" && strings.contains(v, want)
	case .Dash: return v == want || strings.has_prefix(v, want) && len(v) > len(want) && v[len(want)] == '-'
	case .Includes:
		rest := v
		for w in strings.fields_iterator(&rest) do if w == want do return true
	}
	return false
}

@(private = "file")
nth_matches :: proc(a, b: i32, index: int) -> bool {
	d := index - int(b)
	if a == 0 do return d == 0
	return d % int(a) == 0 && d / int(a) >= 0
}

@(private = "file")
match_compound :: proc(m: ^Matcher, n: ^Node, comp: ^Compound) -> bool {
	if n.kind == .Shadow_Root {
		// Only :host reaches out of the shadow tree.
		if len(comp.simples) == 0 do return false
		found := false
		for &s in comp.simples {
			#partial switch s.kind {
			case .Host:
				if s.list != nil && !any_match(m, n.rare.host, s.list) do return false
				found = true
			case .Is, .Where:
				if !any_match(m, n, s.list) do return false
				found = true
			case .Not: if any_match(m, n, s.list) do return false
			case .Attr, .Class, .Id, .State, .Tag: return false
			}
		}
		return found
	}
	if n.kind != .Element do return false
	for &s in comp.simples {
		switch s.kind {
		case .Universal:
		case .Tag: if n.tag != s.name do return false
		case .Id: if n.id != s.name do return false
		case .Class: if !has_class_atom(n, s.name) do return false
		case .Attr: if !attr_matches(n, &s) do return false
		case .State: if (s.state in n.state) == s.negate do return false
		case .Is, .Where: if !any_match(m, n, s.list) do return false
		case .Not: if any_match(m, n, s.list) do return false
		case .Has: if !match_has(m, n, s.list) do return false
		case .Root: if n != m.doc.html do return false
		case .First_Child:
			dep(m, n, {.Dep_First})
			if previous_element(n) != nil do return false
		case .Last_Child:
			dep(m, n, {.Dep_Last})
			if next_element(n) != nil do return false
		case .Only_Child:
			dep(m, n, {.Dep_First, .Dep_Last})
			if previous_element(n) != nil || next_element(n) != nil do return false
		case .First_Of_Type:
			dep(m, n, {.Dep_Nth})
			for p := previous_element(n); p != nil; p = previous_element(p) do if p.tag == n.tag do return false
		case .Last_Of_Type:
			dep(m, n, {.Dep_Nth})
			for p := next_element(n); p != nil; p = next_element(p) do if p.tag == n.tag do return false
		case .Nth_Child:
			dep(m, n, {.Dep_Nth})
			if !nth_matches(s.a, s.b, element_index(n) + 1) do return false
		case .Nth_Of_Type:
			dep(m, n, {.Dep_Nth})
			k := 1
			for p := previous_element(n); p != nil; p = previous_element(p) do if p.tag == n.tag do k += 1
			if !nth_matches(s.a, s.b, k) do return false
		case .Nth_Last_Child:
			dep(m, n, {.Dep_Nth})
			k := 1
			for p := next_element(n); p != nil; p = next_element(p) do k += 1
			if !nth_matches(s.a, s.b, k) do return false
		case .Empty:
			if !m.query do n.flags += {.Dep_Empty}
			for c := n.first; c != nil; c = c.next do if c.kind != .Comment && !(c.kind == .Text && len(c.text) == 0) do return false
		case .Lang:
			lang := m.doc.lang
			for p := n; p != nil; p = composed_parent(p) do if p.kind == .Element do if v, ok := get_attribute(p, "lang"); ok {
				lang = v
				break
			}
			want := atom_string(s.value)
			if !(lang == want || strings.has_prefix(lang, want) && lang[len(want)] == '-') do return false
		case .Dir:
			rtl := n.style != nil && n.style.direction == .Rtl
			if rtl != (atom_string(s.value) == "rtl") do return false
		case .Host, .Never: return false
		}
	}
	return true
}

@(private = "file")
match_has :: proc(m: ^Matcher, n: ^Node, list: []^Complex) -> bool {
	idx := m.query ? 64 : has_index(m.doc, list)
	if idx < 64 {
		bit := u64(1) << u64(idx)
		if n.has_known & bit != 0 do return n.has_bits & bit != 0
		v := has_eval(m, n, list)
		n.has_known |= bit
		if v do n.has_bits |= bit
		else do n.has_bits &~= bit
		return v
	}
	return has_eval(m, n, list)
}

@(private = "file")
has_eval :: proc(m: ^Matcher, n: ^Node, list: []^Complex) -> bool {
	inner := Matcher{doc = m.doc, query = true, anchor = n}
	for c in list {
		if c.compounds[0].comb == .Adjacent || c.compounds[0].comb == .General {
			for s := next_element(n); s != nil; s = next_element(s) {
				if match_complex(&inner, s, c) do return true
				for d := s.first; d != nil && len(c.compounds) > 1; d = next_node(d, s) do if d.kind == .Element && match_complex(&inner, d, c) do return true
				if c.compounds[0].comb == .Adjacent do break
			}
			continue
		}
		shallow := len(c.compounds) == 1 && c.compounds[0].comb == .Child
		for d := n.first; d != nil; d = shallow ? d.next : next_node(d, n) {
			if d.kind == .Element && match_complex(&inner, d, c) do return true
		}
	}
	return false
}

// ---- collecting ----

@(private)
Match_Buckets :: struct { lists: [Pseudo][dynamic]Matched }

@(private = "file")
SCOPE_INNER :: u64(1) << 62
@(private = "file")
SCOPE_AUTHOR :: u64(2) << 62

@(private = "file")
try_entry :: proc(m: ^Matcher, rs: ^Rule_Set, n, style_node: ^Node, e: ^Entry, scope: u64, out: ^Match_Buckets) {
	for c := e.rule.cond; c != nil; c = c.parent {
		if c.kind == .Media {
			if !media_result(m.doc, rs, c) do return
		} else if !container_matches(m, style_node, c) do return
	}
	if !match_complex(m, n, e.rule.sel) do return
	append(&out.lists[e.rule.sel.pseudo], Matched{e, scope | e.key})
}

@(private = "file")
try_index :: proc(m: ^Matcher, rs: ^Rule_Set, n: ^Node, key: u64, scope: u64, out: ^Match_Buckets) {
	list, ok := rs.index[key]
	if !ok do return
	for e in list do try_entry(m, rs, n, n, e, scope, out)
}

@(private = "file")
collect_scope :: proc(m: ^Matcher, rs: ^Rule_Set, n: ^Node, scope: u64, out: ^Match_Buckets) {
	if n.id != 0 do try_index(m, rs, n, key_make(.Id, u64(n.id)), scope, out)
	if n.class != nil {
		for a in n.class.atoms do try_index(m, rs, n, key_make(.Class, u64(a)), scope, out)
		try_index(m, rs, n, key_make(.Attr, u64(attr_class)), scope, out)
	}
	if len(n.inline) > 0 do try_index(m, rs, n, key_make(.Attr, u64(attr_style)), scope, out)
	for a in n.attrs {
		try_index(m, rs, n, key_make(.Attr, u64(a.name)), scope, out)
		try_index(m, rs, n, key_attr_value(a.name, a.hash), scope, out)
	}
	try_index(m, rs, n, key_make(.Tag, u64(n.tag)), scope, out)
	for e in rs.universal do try_entry(m, rs, n, n, e, scope, out)
}

@(private)
scope_rules :: proc(doc: ^Document, root: ^Node) -> ^Rule_Set {
	if root.rare == nil || len(root.rare.sheets) == 0 do return nil
	if root.rare.rules == nil do root.rare.rules = rule_set_build(doc, root.rare.sheets[:])
	return root.rare.rules
}

// Fills the lists (temp memory), sorted by cascade order.
@(private)
collect_matches :: proc(m: ^Matcher, n: ^Node, out: ^Match_Buckets) {
	for &l in out.lists do l = make([dynamic]Matched, 0, 0, context.temp_allocator)
	collect_scope(m, m.doc.ua_rules, n, 0, out)
	root := root_node(n)
	if root.kind == .Shadow_Root || root.kind == .Document {
		if rs := scope_rules(m.doc, root); rs != nil do collect_scope(m, rs, n, SCOPE_AUTHOR, out)
	}
	if n.rare != nil {
		if sh := n.rare.shadow; sh != nil do if rs := scope_rules(m.doc, sh); rs != nil {
			for e in rs.host do try_entry(m, rs, sh, n, e, SCOPE_INNER, out)
		}
		for slot := n.rare.slot; slot != nil; slot = slot.rare == nil ? nil : slot.rare.slot {
			rs := scope_rules(m.doc, root_node(slot))
			if rs == nil do continue
			for e in rs.slotted {
				if !any_match(m, n, e.rule.sel.slotted) || !match_complex(m, slot, e.rule.sel) do continue
				append(&out.lists[.None], Matched{e, SCOPE_INNER | e.key})
			}
		}
	}
	for &l in out.lists do if len(l) > 1 {
		slice.sort_by(l[:], proc(a, b: Matched) -> bool {return a.key < b.key})
		// An entry can be found through several keys.
		k := 1
		for i in 1 ..< len(l) do if l[i].entry != l[k - 1].entry {
			l[k] = l[i]
			k += 1
		}
		resize(&l, k)
	}
}

// ---- invalidation ----

// Marks style work on `n` and the path to the root.
@(private)
mark_style :: proc(n: ^Node, f: Node_Flags) {
	n.flags += f
	n.doc.style_dirty = true
	for p := flat_parent(n); p != nil && !(.Style_Child in p.flags); p = flat_parent(p) do p.flags += {.Style_Child}
	request_frame(n.doc)
}

@(private = "file")
has_key :: proc(n: ^Node, key: u64) -> bool {
	a := Atom(key & 0xffffffff)
	#partial switch Key_Kind(key >> 56) {
	case .Id: return n.id == a
	case .Class: return has_class_atom(n, a)
	case .Tag: return n.tag == a
	case .Attr: return has_attr_atom(n, a)
	case .Attr_Value: for x in n.attrs do if key_attr_value(x.name, x.hash) == key do return true
	}
	return false
}

@(private = "file")
has_attr_atom :: proc(n: ^Node, a: Atom) -> bool {
	if a == attr_class do return n.class != nil
	if a == attr_id do return n.id != 0
	if a == attr_style do return len(n.inline) > 0
	for x in n.attrs do if x.name == a do return true
	return false
}

@(private = "file")
mark_descendants :: proc(n: ^Node, keys: []u64) {
	for c := n.first; c != nil; c = c.next {
		if c.kind != .Element || .Style_Subtree in c.flags do continue
		if .Style_Self not_in c.flags do for k in keys do if has_key(c, k) {
			mark_style(c, {.Style_Self})
			break
		}
		if c.first != nil do mark_descendants(c, keys)
	}
}

@(private = "file")
apply_inval :: proc(n: ^Node, v: ^Inval, shadow: ^Node) {
	if v.self do mark_style(n, {.Style_Self})
	if v.all {
		if shadow == nil do mark_style(n, {.Style_Self, .Style_Subtree})
		else do for c := shadow.first; c != nil; c = c.next do if c.kind == .Element do mark_style(c, {.Style_Self, .Style_Subtree})
	} else if len(v.desc) > 0 do mark_descendants(shadow != nil ? shadow : n, v.desc[:])
	if v.sibling do for s := next_element(n); s != nil; s = next_element(s) {
		mark_style(s, v.sibling_deep ? {.Style_Self, .Style_Subtree} : {.Style_Self})
	}
	if v.has do has_check(n)
}

// Re-evaluates memoized :has() results that may involve `n`.
@(private = "file")
has_check :: proc(n: ^Node) {
	adjacent, general: bool
	for _, rs in n.doc.rule_sets {
		adjacent ||= rs.has_adjacent
		general ||= rs.has_general
	}
	check :: proc(p: ^Node) {if p.has_known != 0 do mark_style(p, {.Has_Check})}
	for p := n; p != nil; p = p.parent {
		if p.kind != .Element do continue
		if p != n do check(p)
		if general do for s := previous_element(p); s != nil; s = previous_element(s) do check(s)
		else if adjacent do if s := previous_element(p); s != nil do check(s)
	}
}

// Called by the style pass for nodes with Has_Check.
@(private)
has_recheck :: proc(m: ^Matcher, n: ^Node) {
	known, old := n.has_known, n.has_bits
	n.has_known, n.has_bits = 0, 0
	for list, i in m.doc.has_lists {
		if i >= 64 do break
		bit := u64(1) << u64(i)
		if known & bit == 0 do continue
		if match_has(m, n, list) != (old & bit != 0) do feature_changed(n, key_make(.Has, u64(i)))
	}
}

@(private = "file")
feature_changed :: proc(n: ^Node, key: u64) {
	doc := n.doc
	if v, ok := &doc.ua_rules.inval[key]; ok do apply_inval(n, v, nil)
	root := root_node(n)
	if (root.kind == .Document || root.kind == .Shadow_Root) && root.rare != nil && root.rare.rules != nil {
		if v, ok := &root.rare.rules.inval[key]; ok do apply_inval(n, v, nil)
	}
	if n.rare == nil do return
	if sh := n.rare.shadow; sh != nil && sh.rare.rules != nil do if v, ok := &sh.rare.rules.inval[key]; ok do apply_inval(n, v, sh)
	if sl := n.rare.slot; sl != nil do if rs := root_node(sl).rare.rules; rs != nil do if v, ok := &rs.inval[key]; ok && (v.self || v.all) {
		mark_style(n, {.Style_Self})
	}
}

@(private)
class_changed :: proc(n: ^Node, old, new_: ^Class_Set) {
	if old != nil do for a in old.atoms do if new_ == nil || !slice.contains(new_.atoms, a) do feature_changed(n, key_make(.Class, u64(a)))
	if new_ != nil do for a in new_.atoms do if old == nil || !slice.contains(old.atoms, a) do feature_changed(n, key_make(.Class, u64(a)))
	feature_changed(n, key_make(.Attr, u64(attr_class)))
	notify_attribute(n, attr_class, old == nil ? "" : old.text)
}

@(private)
id_changed :: proc(n: ^Node, old, new_: Atom) {
	if old != 0 do feature_changed(n, key_make(.Id, u64(old)))
	if new_ != 0 do feature_changed(n, key_make(.Id, u64(new_)))
	notify_attribute(n, attr_id, atom_string(old))
}

@(private)
attribute_changed :: proc(n: ^Node, name: Atom, old_hash, new_hash: u64, old: string, had: bool) {
	feature_changed(n, key_make(.Attr, u64(name)))
	attribute_effect(n, name)
	notify_attribute(n, name, old)
	if n.doc.accessibility != nil do accessible_attribute_changed(n, name)
}

@(private)
set_state :: proc(n: ^Node, s: State_Bit, on: bool) {
	if (s in n.state) == on do return
	if on do n.state += {s}
	else do n.state -= {s}
	feature_changed(n, key_make(.State, u64(s)))
}

// Structural pseudo-classes and :has() after children of `p` changed around the gap between `prev` and `next`.
@(private)
structure_changed :: proc(p, prev, next: ^Node, moved: []^Node) {
	f := p.flags
	el_prev, el_next := prev, next
	for el_prev != nil && el_prev.kind != .Element do el_prev = el_prev.prev
	for el_next != nil && el_next.kind != .Element do el_next = el_next.next
	deep := Node_Flags{.Style_Self}
	if .Dep_Deep in f do deep += {.Style_Subtree}
	if .Dep_First in f && el_prev == nil && el_next != nil do mark_style(el_next, {.Style_Self, .Style_Subtree})
	if .Dep_Last in f && el_next == nil && el_prev != nil do mark_style(el_prev, {.Style_Self, .Style_Subtree})
	if .Dep_Nth in f {
		for c := first_element(p); c != nil; c = next_element(c) do mark_style(c, {.Style_Self, .Style_Subtree})
	} else if .Dep_General in f {
		for c := el_next; c != nil; c = next_element(c) do mark_style(c, deep)
	} else if .Dep_Adjacent in f && el_next != nil do mark_style(el_next, deep)
	if .Dep_Empty in f && p.kind == .Element do mark_style(p, {.Style_Self, .Style_Subtree})

	root := root_node(p)
	if root.rare == nil || root.rare.rules == nil do return
	rs := root.rare.rules
	if len(rs.has_keys) == 0 && !rs.has_any do return
	hit := rs.has_any
	if !hit do scan: for top in moved {
		for n := top; n != nil; n = next_node(n, top) {
			if n.kind != .Element do continue
			if n.id != 0 && key_make(.Id, u64(n.id)) in rs.has_keys || key_make(.Tag, u64(n.tag)) in rs.has_keys {hit = true; break scan}
			for a in class_list(n) do if key_make(.Class, u64(a)) in rs.has_keys {hit = true; break scan}
			for a in n.attrs do if key_make(.Attr, u64(a.name)) in rs.has_keys {hit = true; break scan}
		}
	}
	if !hit do return
	check :: proc(p: ^Node) {if p.has_known != 0 do mark_style(p, {.Has_Check})}
	for c := p; c != nil; c = c.parent do if c.kind == .Element {
		check(c)
		if rs.has_general do for s := previous_element(c); s != nil; s = previous_element(s) do check(s)
		else if rs.has_adjacent do if s := previous_element(c); s != nil do check(s)
	}
	if el_prev != nil do for s := el_prev; s != nil; s = previous_element(s) {
		check(s)
		if !rs.has_general do break
	}
}

// ---- DOM queries ----

@(private = "file")
query_cache: map[string][]^Complex

@(private = "file")
query_parse :: proc(selector: string) -> []^Complex {
	if l, ok := query_cache[selector]; ok do return l
	if query_cache == nil do query_cache = make(map[string][]^Complex, 64, heap())
	l, _ := parse_selector_list(css_tokenize(selector), nil)
	query_cache[strings.clone(selector, heap())] = l
	return l
}

// el.matches(selector). An invalid selector matches nothing.
matches :: proc(el: ^Element, selector: string) -> bool {
	m := Matcher{doc = el.doc, query = true}
	return any_match(&m, el, query_parse(selector))
}

// el.closest(selector)
closest :: proc(el: ^Node, selector: string) -> ^Element {
	m := Matcher{doc = el.doc, query = true}
	list := query_parse(selector)
	for n := el; n != nil; n = n.parent do if n.kind == .Element && any_match(&m, n, list) do return n
	return nil
}

// root.querySelector(selector); does not enter shadow trees.
query :: proc(root: ^Node, selector: string) -> ^Element {
	m := Matcher{doc = root.doc, query = true}
	list := query_parse(selector)
	for n := root.first; n != nil; n = next_node(n, root) do if n.kind == .Element && any_match(&m, n, list) do return n
	return nil
}

// root.querySelectorAll(selector), in document order.
query_all :: proc(root: ^Node, selector: string, allocator := context.temp_allocator) -> []^Element {
	m := Matcher{doc = root.doc, query = true}
	list := query_parse(selector)
	out := make([dynamic]^Element, 0, 8, allocator)
	for n := root.first; n != nil; n = next_node(n, root) do if n.kind == .Element && any_match(&m, n, list) do append(&out, n)
	return out[:]
}

get_element_by_id :: proc(root: ^Node, id: string) -> ^Element {
	a, ok := atom_find(id)
	if !ok || a == 0 do return nil
	for n := root.first; n != nil; n = next_node(n, root) do if n.id == a do return n
	return nil
}

get_elements_by_class :: proc(root: ^Node, name: string, allocator := context.temp_allocator) -> []^Element {
	out := make([dynamic]^Element, 0, 8, allocator)
	a, ok := atom_find(name)
	if ok do for n := root.first; n != nil; n = next_node(n, root) do if n.kind == .Element && has_class_atom(n, a) do append(&out, n)
	return out[:]
}

get_elements_by_tag :: proc(root: ^Node, tag: string, allocator := context.temp_allocator) -> []^Element {
	out := make([dynamic]^Element, 0, 8, allocator)
	a, ok := atom_find(tag)
	if ok do for n := root.first; n != nil; n = next_node(n, root) do if n.kind == .Element && n.tag == a do append(&out, n)
	return out[:]
}

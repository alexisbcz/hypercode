// Style recalculation: cascade, sharing of computed styles, generated content, and the inline style API.
package dom

import "core:mem"
import "core:slice"
import "core:strings"
import "hc:base"

// ---- computed style lifetime ----

// Zeroed. Rows with inline styles get a new style whenever one of their values changes.
@(private = "file")
style_alloc :: proc(doc: ^Document) -> ^Style {
	p, _ := buffer_alloc(doc, size_of(Style))
	return (^Style)(mem.zero(p, size_of(Style)))
}

@(private)
style_new :: proc(doc: ^Document, from: ^Style) -> ^Style {
	s := style_alloc(doc)
	s^ = from^
	s.id = new_id()
	s.refs = 1
	s.cached = false
	s.vars = vars_retain(from.vars)
	if s.matches != nil do s.matches.refs += 1
	return s
}

@(private)
style_retain :: proc(s: ^Style) -> ^Style {
	if s != nil do s.refs += 1
	return s
}

@(private)
style_release :: proc(doc: ^Document, s: ^Style) {
	if s == nil do return
	s.refs -= 1
	if s.refs > 0 do return
	vars_release(s.vars)
	matches_release(s.matches)
	buffer_free(doc, s, buffer_size(size_of(Style)))
}

@(private = "file")
matches_release :: proc(m: ^Match_List) {
	if m == nil do return
	m.refs -= 1
	if m.refs > 0 do return
	delete(m.items, heap())
	free(m, heap())
}

@(private)
style_cache_clear :: proc(doc: ^Document) {
	for _, list in doc.style_cache {
		for s in list {
			s.cached = false
			style_release(doc, s)
		}
		delete(list)
	}
	clear(&doc.style_cache)
	doc.style_cache_count = 0
}

// Drops styles only the cache still refers to.
@(private)
style_cache_trim :: proc(doc: ^Document) {
	if doc.style_cache_count < 4096 do return
	doc.style_cache_count = 0
	dead := make([dynamic]u64, 0, 64, context.temp_allocator)
	for key, &list in doc.style_cache {
		k := 0
		for s in list {
			if s.refs == 1 {
				s.cached = false
				style_release(doc, s)
				continue
			}
			list[k] = s
			k += 1
		}
		resize(&list, k)
		doc.style_cache_count += k
		if k == 0 do append(&dead, key)
	}
	for key in dead {
		delete(doc.style_cache[key])
		delete_key(&doc.style_cache, key)
	}
}

// ---- cascade ----

@(private = "file")
matches_hash :: proc(items: []Matched) -> u64 {
	h: u64 = 0x9e3779b97f4a7c15
	for m in items do h = hash_mix(h, u64(uintptr(m.entry)) ~ m.key)
	return h
}

@(private = "file")
matches_equal :: proc(a, b: []Matched) -> bool {
	return len(a) == len(b) && (len(a) == 0 || mem.compare_ptrs(raw_data(a), raw_data(b), len(a) * size_of(Matched)) == 0)
}

@(private)
scheme_is_dark :: proc(doc: ^Document, s: ^Style) -> bool {
	if s.scheme_light && s.scheme_dark do return doc != nil && doc.dark
	return s.scheme_dark
}

// Builds a style from ordered declarations. `inline` declarations win over normal rules, their important ones over all.
@(private)
style_compute :: proc(doc: ^Document, n: ^Node, parent: ^Style, items: []Matched, matches: ^Match_List, inline: []Decl, presentation: []Decl) -> ^Style {
	s := style_alloc(doc)
	s^ = initial_style
	s.inh = parent.inh
	s.id = new_id()
	s.refs = 1
	s.matches = matches
	if matches != nil do matches.refs += 1

	order := make([dynamic]^Decl, 0, 64, context.temp_allocator)
	// Presentation attributes sit between the UA sheet and author rules.
	pres_done := len(presentation) == 0
	has_important := false
	has_custom := false
	push :: proc(order: ^[dynamic]^Decl, decls: []Decl, important: bool, has_important, has_custom: ^bool) {
		for &d in decls {
			if d.important != important {
				if d.important do has_important^ = true
				continue
			}
			if d.prop == .Custom do has_custom^ = true
			append(order, &d)
		}
	}
	for m in items {
		if !pres_done && m.key >> 62 != 0 {
			push(&order, presentation, false, &has_important, &has_custom)
			pres_done = true
		}
		push(&order, m.entry.rule.decls, false, &has_important, &has_custom)
	}
	if !pres_done do push(&order, presentation, false, &has_important, &has_custom)
	push(&order, inline, false, &has_important, &has_custom)
	if has_important {
		dummy: bool
		imp := slice.clone(items, context.temp_allocator)
		// Origins and layers reverse for important declarations.
		for &m in imp do m.key = (3 - m.key >> 62) << 62 | m.entry.important_key
		slice.sort_by(imp, proc(a, b: Matched) -> bool {return a.key < b.key})
		for m in imp do push(&order, m.entry.rule.decls, true, &dummy, &has_custom)
		push(&order, inline, true, &dummy, &has_custom)
	}

	if has_custom {
		custom := make([dynamic]^Decl, 0, 32, context.temp_allocator)
		for d in order do if d.prop == .Custom do append(&custom, d)
		s.vars = vars_create(parent.vars, custom[:])
	} else do s.vars = vars_retain(parent.vars)

	ctx := Value_Ctx{doc = doc, node = n, s = s, parent = parent, font_size = f64(s.font_size)}
	// `all` resets every earlier declaration.
	first := 0
	fonts := false
	#reverse for d, i in order do if d.prop == .All {
		first = i
		break
	}
	for d in order[first:] do if prop_phase(d.prop) == 1 {
		fonts = true
		apply_decl(&ctx, d)
		ctx.font_size = f64(s.font_size)
	}
	// Second pass: line-height, colors and spacing see the final font size and color scheme.
	if fonts do for d in order[first:] do if prop_phase(d.prop) == 1 do apply_decl(&ctx, d)
	ctx.font_size = f64(s.font_size)
	for d in order[first:] do if prop_phase(d.prop) == 2 do apply_decl(&ctx, d)
	style_finish(n, s, parent)
	return s
}

// currentColor defaults, decoration propagation, and display adjustments.
@(private = "file")
style_finish :: proc(n: ^Node, s, parent: ^Style) {
	for i in 0 ..< 4 do if Color_Field(i) not_in s.color_set do s.border_color[i] = s.color
	if .Outline not_in s.color_set do s.outline_color = s.color
	// Percentages of border radius and the like stay lengths; nothing else depends on layout here.
	if s.float != .None || s.position == .Absolute || s.position == .Fixed || parent.display == .Flex || parent.display == .Inline_Flex ||
	   parent.display == .Grid || parent.display == .Inline_Grid {
		#partial switch s.display {
		case .Inline, .Inline_Block: s.display = .Block
		case .Inline_Flex: s.display = .Flex
		case .Inline_Grid: s.display = .Grid
		case .Inline_Table: s.display = .Table
		}
	}
	if s.position == .Absolute || s.position == .Fixed do s.float = .None
	// visible next to a scrolling axis computes to auto, clip to hidden.
	x_scrolls := s.overflow_x == .Auto || s.overflow_x == .Scroll || s.overflow_x == .Hidden
	y_scrolls := s.overflow_y == .Auto || s.overflow_y == .Scroll || s.overflow_y == .Hidden
	if x_scrolls && s.overflow_y == .Visible do s.overflow_y = .Auto
	if y_scrolls && s.overflow_x == .Visible do s.overflow_x = .Auto
	if s.own_deco.lines != {} {
		s.deco = s.own_deco
		if s.deco.current || s.deco.color == {} do s.deco.color = s.color
	} else if s.display == .Inline_Block || s.display == .Inline_Flex || s.float != .None || s.position == .Absolute || s.position == .Fixed {
		s.deco = {}
	}
}

// Properties whose inline value can be patched onto a shared style without recomputing the rest.
@(private = "file")
inline_is_simple :: proc(inline: []Decl) -> bool {
	for d in inline {
		if d.important || d.var do return false
		#partial switch d.prop {
		case .Custom, .All, .Font, .Font_Size, .Font_Family, .Font_Weight, .Font_Style, .Font_Feature_Settings, .Font_Variation_Settings,
		     .Line_Height, .Letter_Spacing, .Color_Scheme, .Color, .Direction, .Text_Decoration, .Text_Decoration_Line, .Text_Decoration_Color,
		     .Text_Decoration_Style, .Text_Decoration_Thickness: return false
		}
	}
	return true
}

@(private = "file")
any_important :: proc(items: []Matched) -> bool {
	for m in items do for d in m.entry.rule.decls do if d.important do return true
	return false
}

// Cached lookup by parent style and matched rules. The result is retained for the caller.
@(private = "file")
style_shared :: proc(doc: ^Document, n: ^Node, parent: ^Style, items: []Matched, used_container: bool) -> ^Style {
	h := matches_hash(items)
	key := hash_mix(hash_mix(h, parent.id), u64(used_container))
	if list, ok := doc.style_cache[key]; ok do for s in list {
		if s.parent_id == parent.id && matches_equal(s.matches.items, items) do return style_retain(s)
	}
	m := new(Match_List, heap())
	m.items = slice.clone(items, heap())
	m.hash = h
	s := style_compute(doc, n, parent, items, m, nil, nil)
	s.parent_id = parent.id
	if s.uses_container do return s // depends on the container's size
	s.uses_container = used_container
	if key not_in doc.style_cache do doc.style_cache[key] = make([dynamic]^Style, 0, 1, doc.allocator)
	list := &doc.style_cache[key]
	append(list, style_retain(s))
	s.cached = true
	doc.style_cache_count += 1
	return s
}

@(private)
style_resolve :: proc(doc: ^Document, n: ^Node, parent: ^Style, items: []Matched, used_container: bool, inline, presentation: []Decl) -> ^Style {
	if len(presentation) == 0 {
		if len(inline) == 0 do return style_shared(doc, n, parent, items, used_container)
		if inline_is_simple(inline) && !any_important(items) {
			shared := style_shared(doc, n, parent, items, used_container)
			s := style_new(doc, shared)
			style_release(doc, shared)
			ctx := Value_Ctx{doc = doc, node = n, s = s, parent = parent, font_size = f64(s.font_size)}
			for &d in inline do apply_decl(&ctx, &d)
			style_finish(n, s, parent)
			return s
		}
	}
	m := new(Match_List, heap())
	m.items = slice.clone(items, heap())
	m.hash = matches_hash(items)
	s := style_compute(doc, n, parent, items, m, inline, presentation)
	s.uses_container |= used_container
	return s
}

// SVG attributes that act as styles.
@(private = "file")
presentation_decls :: proc(n: ^Node) -> []Decl {
	if .Svg not_in n.flags do return nil
	out := make([dynamic]Decl, 0, 4, context.temp_allocator)
	for a in n.attrs {
		p := Prop.None
		switch atom_string(a.name) {
		case "fill": p = .Fill
		case "stroke": p = .Stroke
		case "stroke-width": p = .Stroke_Width
		case "fill-rule": p = .Fill_Rule
		case "opacity": p = .Opacity
		case "fill-opacity": p = .Fill_Opacity
		case "stroke-opacity": p = .Stroke_Opacity
		case "color": p = .Color
		case "display": p = .Display
		case "visibility": p = .Visibility
		case "transform-origin": p = .Transform_Origin
		case "width", "height":
			if atom_string(n.tag) == "svg" do p = atom_string(a.name) == "width" ? .Width : .Height
		}
		if p == .None do continue
		t := css_tokenize(a.value)
		if len(t) == 1 && t[0].kind == .Number && t[0].unit == .None && (p == .Width || p == .Height) do t[0].unit = .Px
		append(&out, Decl{prop = p, tokens = t, var = has_var(t)})
	}
	return out[:]
}

// ---- recalculation ----

@(private = "file")
Force :: enum u8 { None, Inherit, Full }

@(private)
style_flush :: proc(doc: ^Document) {
	if !doc.style_dirty do return
	doc.style_dirty = false
	doc.busy += 1
	m := Matcher{doc = doc}
	root_style := &initial_style
	it := flat_iter(doc.root)
	for c in flat_next(&it) do if c.kind == .Element do recalc(&m, c, root_style, .None)
	doc.root.flags -= {.Style_Child, .Style_Self, .Style_Subtree}
	doc.busy -= 1
	style_cache_trim(doc)
	rule_sets_sweep(doc)
}

@(private = "file")
recalc :: proc(m: ^Matcher, n: ^Node, parent: ^Style, forced: Force) {
	if .Has_Check in n.flags {
		n.flags -= {.Has_Check}
		has_recheck(m, n)
	}
	f := n.flags
	n.flags -= {.Style_Self, .Style_Subtree, .Style_Inherit, .Style_Child}
	force := forced
	if n.style == nil do force = .Full
	if .Style_Subtree in f do force = .Full
	child_force := force == .Full && (.Style_Subtree in f || forced == .Full || n.style == nil) ? Force.Full : Force.None
	if force == .Full || .Style_Self in f || force == .Inherit || .Style_Inherit in f {
		old := n.style
		was_none := old == nil || old.display == .None
		inh_changed := restyle(m, n, parent, force == .Full || .Style_Self in f)
		if was_none && n.style.display != .None do child_force = .Full
		if child_force == .None && inh_changed do child_force = .Inherit
	}
	if n.style.display == .None do return
	if child_force == .None && .Style_Child not_in f do return
	it := flat_iter(n)
	for c in flat_next(&it) {
		if c.kind != .Element || .Generated in c.flags && c.style_owned do continue
		if child_force != .None || c.flags & {.Style_Self, .Style_Subtree, .Style_Inherit, .Style_Child, .Has_Check} != {} || c.style == nil {
			recalc(m, c, n.style, child_force)
		}
	}
}

// Computes and installs the style of `n`. Returns whether inherited values changed.
@(private = "file")
restyle :: proc(m: ^Matcher, n: ^Node, parent: ^Style, rematch: bool) -> bool {
	doc := m.doc
	old := style_retain(n.style)
	defer style_release(doc, old)
	parent_style := parent
	new_style: ^Style
	buckets: Match_Buckets
	base_old := n.rare != nil && n.rare.base_style != nil ? n.rare.base_style : n.style
	if rematch || base_old == nil {
		m.used_container = false
		n.has_known = 0
		n.flags -= {.Dep_Empty}
		collect_matches(m, n, &buckets)
		used := m.used_container
		new_style = style_resolve(doc, n, parent_style, buckets.lists[.None][:], used, n.inline[:], presentation_decls(n))
	} else {
		items := base_old.matches == nil ? nil : base_old.matches.items
		new_style = style_resolve(doc, n, parent_style, items, base_old.uses_container, n.inline[:], presentation_decls(n))
	}
	new_style = animations_update(doc, n, old, new_style)
	install_style(n, new_style)
	restyle_pseudos(m, n, rematch ? &buckets : nil)
	if old == nil do return true
	return mem.compare_ptrs(&old.inh, &n.style.inh, size_of(Inherited)) != 0 || !vars_equal(old.vars, n.style.vars) ||
	       old.display != n.style.display && (is_item_container(old.display) != is_item_container(n.style.display))
}

@(private = "file")
is_item_container :: proc(d: Display) -> bool {return d == .Flex || d == .Inline_Flex || d == .Grid || d == .Inline_Grid}

// Takes ownership of `s` and triggers the work its difference to the old style requires.
@(private)
install_style :: proc(n: ^Node, s: ^Style) {
	old := n.style
	if old == s {
		style_release(n.doc, s)
		return
	}
	n.style = s
	if old == nil {
		style_effects(n, nil, {.Layout, .Stacking, .Paint})
		return
	}
	e := style_diff(old, s)
	n.style = s
	if e != {} do style_effects(n, old, e)
	style_release(n.doc, old)
}

@(private = "file")
style_effects :: proc(n: ^Node, old: ^Style, e: Effects) {
	s := n.style
	if .Layout in e {
		structural := old == nil || old.display != s.display || old.position != s.position || old.float != s.float
		if structural {
			if old != nil && (old.position == .Absolute || old.position == .Fixed || s.position == .Absolute || s.position == .Fixed) do unplace_abs_subtree(n)
			mark_layout_child(n)
		} else if old != nil && s.position != .Absolute && s.position != .Fixed {
			mark_layout_child(n) // the parent depends on margins, sizes and flex factors
		} else do mark_layout(n)
	}
	if .Inset in e {
		if s.position == .Absolute || s.position == .Fixed do mark_position(n, old)
		else if s.position != .Static do mark_moved(n)
	}
	if .Stacking in e || .Composite in e && old != nil && creates_context(old) != creates_context(s) do mark_stacking(n)
	if .Paint in e || .Text in e do mark_paint(n)
	if .Composite in e do mark_moved(n)
}

// ::before, ::after, and the styles of parts that are painted without a box.
@(private = "file")
restyle_pseudos :: proc(m: ^Matcher, n: ^Node, buckets: ^Match_Buckets) {
	doc := m.doc
	for p in ([]Pseudo{.Before, .After}) {
		slot := p == .Before ? &n.before : &n.after
		items: []Matched
		if buckets != nil do items = buckets.lists[p][:]
		else if slot^ != nil do items = slot^.style.matches.items
		s: ^Style
		if len(items) > 0 {
			s = style_resolve(doc, n, n.style, items, m.used_container, nil, nil)
			if s.content_mode != .List || s.display == .None {
				style_release(doc, s)
				s = nil
			}
		}
		if s == nil {
			if slot^ != nil {
				destroy_detached(slot^)
				slot^ = nil
				mark_children_layout(n)
			}
			continue
		}
		if slot^ == nil {
			g := node_new(doc, .Element)
			g.flags += {.Generated}
			g.tag = atom(p == .Before ? "::before" : "::after")
			g.parent = n
			g.style_owned = true
			slot^ = g
			mark_children_layout(n)
		}
		g := slot^
		old := style_retain(g.style)
		s = animations_update(doc, g, old, s)
		install_style(g, s)
		if old == nil || raw_data(old.content) != raw_data(s.content) || has_attr_content(s) do set_generated_content(n, g)
		style_release(doc, old)
	}
	if buckets == nil {
		// Inherited values changed: recompute from the stored matches.
		if n.rare != nil {
			for &s in n.rare.pseudo do if s != nil {
				fresh := style_resolve(doc, n, n.style, s.matches.items, false, nil, nil)
				style_release(doc, s)
				s = fresh
			}
			for &h in n.rare.highlights {
				fresh := style_resolve(doc, n, n.style, h.style.matches.items, false, nil, nil)
				style_release(doc, h.style)
				h.style = fresh
			}
		}
	} else {
		for p in ([]Pseudo{.Placeholder, .Selection, .Scrollbar, .Scrollbar_Thumb, .Scrollbar_Track, .Scrollbar_Corner, .Marker}) {
			items := buckets.lists[p][:]
			if len(items) == 0 {
				if n.rare != nil && n.rare.pseudo[p] != nil {
					style_release(doc, n.rare.pseudo[p])
					n.rare.pseudo[p] = nil
					mark_paint(n)
				}
				continue
			}
			s := style_resolve(doc, n, n.style, items, false, nil, nil)
			r := rare_get(n)
			old := r.pseudo[p]
			r.pseudo[p] = s
			if old != s {
				if p == .Scrollbar do mark_layout(n)
				mark_paint(n)
			}
			style_release(doc, old)
		}
		items := buckets.lists[.Highlight][:]
		if len(items) > 0 || n.rare != nil && len(n.rare.highlights) > 0 {
			r := rare_get(n)
			for h in r.highlights do style_release(doc, h.style)
			clear(&r.highlights)
			for len(items) > 0 {
				name := items[0].entry.rule.sel.pseudo_arg
				mine := make([dynamic]Matched, 0, 4, context.temp_allocator)
				rest := make([dynamic]Matched, 0, 4, context.temp_allocator)
				for it in items do append(it.entry.rule.sel.pseudo_arg == name ? &mine : &rest, it)
				append(&r.highlights, Highlight_Style{name, style_resolve(doc, n, n.style, mine[:], false, nil, nil)})
				items = rest[:]
			}
		}
	}
	if n.rare != nil && n.rare.control != nil do control_restyle(n)
}

@(private = "file")
has_attr_content :: proc(s: ^Style) -> bool {
	for p in s.content do if p.kind == .Attr do return true
	return false
}

@(private = "file")
append_utf8 :: proc(out: ^[dynamic]u16, s: string) {append(out, ..base.text_units(base.string_to_utf16(s, context.temp_allocator)))}

@(private = "file")
set_generated_content :: proc(owner, g: ^Node) {
	out := make([dynamic]u16, 0, 16, context.temp_allocator)
	for p in g.style.content do switch p.kind {
	case .Text: append_utf8(&out, atom_string(p.atom))
	case .Attr: append_utf8(&out, get_attribute_atom(owner, p.atom))
	case .Url: // painted as a background by the ported rules
	}
	if g.first == nil {
		if len(out) == 0 do return
		t := create_text(g.doc, string16(out[:]))
		link_before(g, t, nil)
		mark_layout(g)
		mark_children_layout(g)
	} else do set_text(g.first, string16(out[:]))
}

// Pseudo style used for painting; nil when no rule matches.
@(private)
pseudo_style :: proc(n: ^Node, p: Pseudo) -> ^Style {return n.rare == nil ? nil : n.rare.pseudo[p]}

// ---- inline style ----

@(private)
inline_clear :: proc(n: ^Node) {
	for &d in n.inline do decl_drop(n.doc, &d)
	clear(&n.inline)
}

@(private = "file")
inline_index :: proc(n: ^Node, p: Prop, custom: Atom) -> int {
	for d, i in n.inline do if d.prop == p && d.custom == custom do return i
	return -1
}

@(private = "file")
inline_changed :: proc(n: ^Node) {
	mark_style(n, {.Style_Self})
	if n.doc.style_attr_selectors do attribute_changed(n, attr_style, 0, 1, "", true)
	else do notify_attribute(n, attr_style, "")
}

// Sets one declaration. The tokens are copied, into the buffer of the old value when there is one.
@(private = "file")
inline_put :: proc(n: ^Node, d: Decl) {
	i := inline_index(n, d.prop, d.custom)
	if i >= 0 && n.inline[i].important == d.important && tokens_equal(n.inline[i].tokens, d.tokens) do return
	// A shorthand replaces its longhands.
	if d.prop > LAST_LONGHAND && d.prop != .Custom do for p in shorthand_longhands(d.prop) do if k := inline_index(n, p, 0); k >= 0 {
		decl_drop(n.doc, &n.inline[k])
		ordered_remove(&n.inline, k)
	}
	i = inline_index(n, d.prop, d.custom)
	if i < 0 {
		inline_append(n, d)
	} else {
		x := n.inline[i]
		buffer_set(n.doc, &x.tokens, &x.capacity, d.tokens)
		x.important, x.var = d.important, d.var
		// The newest declaration comes last.
		ordered_remove(&n.inline, i)
		append(&n.inline, x)
	}
	inline_changed(n)
}

// el.style.prop = value; "" removes the property. An invalid property name is ignored.
style_set :: proc(el: ^Element, prop: Prop, value: string, important := false) {
	if value == "" {
		style_remove(el, prop)
		return
	}
	t := css_tokenize(value)
	if len(t) == 0 || prop == .None || prop == .Ignored || prop == .Custom do return
	t[0].ws = false
	inline_put(el, Decl{prop = prop, tokens = t, important = important, var = has_var(t)})
}

// Fast path for `el.style.top = n + 'px'`.
style_set_px :: proc(el: ^Element, prop: Prop, value: f64) {
	i := inline_index(el, prop, 0)
	t := px_token(value)
	if i >= 0 && len(el.inline[i].tokens) == 1 && !el.inline[i].important {
		if el.inline[i].tokens[0] == t do return
		if i == len(el.inline) - 1 || prop <= LAST_LONGHAND && !later_shorthand(el, i) {
			el.inline[i].tokens[0] = t
			el.inline[i].var = false
			inline_changed(el)
			return
		}
	}
	tokens := [1]Token{t}
	inline_put(el, Decl{prop = prop, tokens = tokens[:]})
}

@(private = "file")
later_shorthand :: proc(el: ^Element, i: int) -> bool {
	for d in el.inline[i + 1:] do if d.prop > LAST_LONGHAND && d.prop != .Custom do return true
	return false
}

// Unitless values: opacity, z-index, flex-grow, order, line-height, font-weight.
style_set_number :: proc(el: ^Element, prop: Prop, value: f64) {
	tokens := [1]Token{{kind = .Number, num = value}}
	inline_put(el, Decl{prop = prop, tokens = tokens[:]})
}

style_remove :: proc(el: ^Element, prop: Prop) {
	changed := false
	if i := inline_index(el, prop, 0); i >= 0 {
		decl_drop(el.doc, &el.inline[i])
		ordered_remove(&el.inline, i)
		changed = true
	}
	if prop > LAST_LONGHAND do for p in shorthand_longhands(prop) do if i := inline_index(el, p, 0); i >= 0 {
		decl_drop(el.doc, &el.inline[i])
		ordered_remove(&el.inline, i)
		changed = true
	}
	if changed do inline_changed(el)
}

// el.style.setProperty(name, value, priority); `name` is the CSS name and may be a custom property.
style_set_property :: proc(el: ^Element, name, value: string, important := false) {
	if strings.has_prefix(name, "--") {
		if value == "" {
			style_remove_property(el, name)
			return
		}
		t := css_tokenize(value)
		if len(t) > 0 do t[0].ws = false
		inline_put(el, Decl{prop = .Custom, custom = atom(name), tokens = t, important = important, var = has_var(t)})
		return
	}
	style_set(el, prop_from_name(name), value, important)
}

style_remove_property :: proc(el: ^Element, name: string) {
	if strings.has_prefix(name, "--") {
		a, ok := atom_find(name)
		if !ok do return
		if i := inline_index(el, .Custom, a); i >= 0 {
			decl_drop(el.doc, &el.inline[i])
			ordered_remove(&el.inline, i)
			inline_changed(el)
		}
		return
	}
	style_remove(el, prop_from_name(name))
}

// el.style.getPropertyValue(name): the inline value only.
style_get_property :: proc(el: ^Element, name: string, allocator := context.temp_allocator) -> string {
	p, custom := prop_from_name(name), Atom(0)
	if strings.has_prefix(name, "--") do p, custom = .Custom, atom(name)
	if i := inline_index(el, p, custom); i >= 0 do return css_tokens_to_string(el.inline[i].tokens, allocator)
	return ""
}
style_get :: proc(el: ^Element, prop: Prop, allocator := context.temp_allocator) -> string {
	if i := inline_index(el, prop, 0); i >= 0 do return css_tokens_to_string(el.inline[i].tokens, allocator)
	return ""
}

// el.style.cssText = css
style_set_css_text :: proc(el: ^Element, css: string) {
	decls := parse_declarations(css, context.temp_allocator)
	same := len(decls) == len(el.inline)
	if same do for d, i in decls do if d.prop != el.inline[i].prop || d.custom != el.inline[i].custom || d.important != el.inline[i].important || !tokens_equal(d.tokens, el.inline[i].tokens) {
		same = false
		break
	}
	if same do return
	inline_clear(el)
	for d in decls do inline_append(el, d)
	inline_changed(el)
}

style_css_text :: proc(el: ^Element, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for d, i in el.inline {
		if i > 0 do strings.write_byte(&b, ' ')
		strings.write_string(&b, d.prop == .Custom ? atom_string(d.custom) : prop_name(d.prop))
		strings.write_string(&b, ": ")
		strings.write_string(&b, css_tokens_to_string(d.tokens))
		if d.important do strings.write_string(&b, " !important")
		strings.write_byte(&b, ';')
	}
	return strings.to_string(b)
}

// ---- getComputedStyle ----

// Up-to-date computed style; borrowed until the next mutation. Never nil for connected, rendered elements;
// elements in display:none subtrees report their last style or the initial one.
computed_style :: proc(el: ^Element) -> ^Style {
	style_flush(el.doc)
	n := el
	if n.kind == .Text do n = flat_parent(n)
	return n == nil || n.style == nil ? &initial_style : n.style
}

// getComputedStyle(el).getPropertyValue(name) for custom properties, colors, lengths, numbers and keywords.
// width, height, margins and paddings report used pixel values.
computed_value :: proc(el: ^Element, name: string, allocator := context.temp_allocator) -> string {
	s := computed_style(el)
	if strings.has_prefix(name, "--") {
		t, ok := vars_get(s.vars, atom(name))
		return ok ? css_tokens_to_string(t, allocator) : ""
	}
	p := prop_from_name(name)
	b := strings.builder_make(allocator)
	write_px :: proc(b: ^strings.Builder, v: f64) {
		write_number(b, v)
		strings.write_string(b, "px")
	}
	#partial switch p {
	case .Width, .Height:
		if s.display != .None && s.display != .Inline {
			w, h := content_size(el)
			write_px(&b, p == .Width ? w : h)
			return strings.to_string(b)
		}
	case .Line_Height:
		if s.line_height.kind == .Normal do return "normal"
		write_px(&b, line_height_px(el.doc, s))
		return strings.to_string(b)
	case .Font_Family:
		for f, i in s.font_family {
			if i > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, atom_string(f))
		}
		return strings.to_string(b)
	case .Font_Weight, .Order, .Z_Index:
		if p == .Z_Index && s.z_auto do return "auto"
		strings.write_int(&b, int(p == .Font_Weight ? s.font_weight : p == .Order ? s.order : s.z_index))
		return strings.to_string(b)
	case .Margin_Top, .Margin_Right, .Margin_Bottom, .Margin_Left:
		layout_flush(el.doc)
		write_px(&b, el.box.mar[int(p) - int(Prop.Margin_Top)])
		return strings.to_string(b)
	case .Padding_Top, .Padding_Right, .Padding_Bottom, .Padding_Left:
		layout_flush(el.doc)
		write_px(&b, el.box.pad[int(p) - int(Prop.Padding_Top)])
		return strings.to_string(b)
	case .Border_Top_Width, .Border_Right_Width, .Border_Bottom_Width, .Border_Left_Width:
		write_px(&b, border_used(s, int(p) - int(Prop.Border_Top_Width)))
		return strings.to_string(b)
	}
	ptr := prop_ptr(s, p)
	switch prop_info[p].interp {
	case .F32:
		v := f64((^f32)(ptr)^)
		#partial switch p {
		case .Opacity, .Flex_Grow, .Flex_Shrink, .Fill_Opacity, .Stroke_Opacity, .Tab_Size: write_number(&b, v)
		case: write_px(&b, v)
		}
	case .Color, .Color_Lazy: return color_to_string((^Color)(ptr)^, allocator)
	case .Length: write_length(&b, (^Length)(ptr)^)
	case .Length2:
		write_length(&b, (^[2]Length)(ptr)[0])
		strings.write_byte(&b, ' ')
		write_length(&b, (^[2]Length)(ptr)[1])
	case .Discrete, .Transform, .Svg_Paint, .Line_Height, .Vec2: return computed_keyword(s, p, allocator)
	}
	return strings.to_string(b)
}

@(private = "file")
write_length :: proc(b: ^strings.Builder, l: Length) {
	switch l.kind {
	case .Auto: strings.write_string(b, "auto")
	case .None: strings.write_string(b, "none")
	case .Min_Content: strings.write_string(b, "min-content")
	case .Max_Content: strings.write_string(b, "max-content")
	case .Fit_Content: strings.write_string(b, "fit-content")
	case .Expr:
		write_number(b, len_resolve(l, 0))
		strings.write_string(b, "px")
	case .Fixed:
		if l.pct != 0 && l.px != 0 do strings.write_string(b, "calc(")
		if l.pct != 0 {
			write_number(b, f64(l.pct) * 100)
			strings.write_byte(b, '%')
			if l.px == 0 do return
			strings.write_string(b, " + ")
		}
		write_number(b, l.px)
		strings.write_string(b, "px")
		if l.pct != 0 do strings.write_byte(b, ')')
	}
}

@(private = "file")
computed_keyword :: proc(s: ^Style, p: Prop, allocator: mem.Allocator) -> string {
	name :: proc(v: $T, allocator: mem.Allocator) -> string {return enum_css_name(v, allocator)}
	#partial switch p {
	case .Display: return name(s.display, allocator)
	case .Position: return name(s.position, allocator)
	case .Visibility: return name(s.visibility, allocator)
	case .White_Space: return name(s.white_space, allocator)
	case .Word_Break: return name(s.word_break, allocator)
	case .Overflow_Wrap: return name(s.overflow_wrap, allocator)
	case .Overflow_X: return name(s.overflow_x, allocator)
	case .Overflow_Y: return name(s.overflow_y, allocator)
	case .Direction: return name(s.direction, allocator)
	case .Text_Align: return name(s.text_align, allocator)
	case .Pointer_Events: return name(s.pointer_events, allocator)
	case .User_Select: return name(s.user_select, allocator)
	case .Box_Sizing: return name(s.box_sizing, allocator)
	case .Font_Style: return name(s.font_style, allocator)
	case .Flex_Direction: return name(s.flex_direction, allocator)
	case .Float: return name(s.float, allocator)
	case .Font_Feature_Settings: return s.font_features == 0 ? "normal" : atom_string(s.font_features)
	case .Font_Variation_Settings: return s.font_variations == 0 ? "normal" : atom_string(s.font_variations)
	case .Transform:
		if s.transform.n == 0 do return "none"
		m := transform_matrix(s, 0, 0)
		b := strings.builder_make(allocator)
		strings.write_string(&b, "matrix(")
		for v, i in m {
			if i > 0 do strings.write_string(&b, ", ")
			write_number(&b, v)
		}
		strings.write_byte(&b, ')')
		return strings.to_string(b)
	}
	return ""
}

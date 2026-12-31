// Applies declarations to a computed style.
package dom

import "core:math"
import "core:reflect"
import "core:slice"
import "core:strings"
import "hc:gfx"

Decl :: struct {
	tokens:    []Token,
	custom:    Atom, // name of a custom property
	prop:      Prop,
	important: bool,
	var:       bool, // contains var()
	capacity:  int, // of `tokens` in an inline style, see buffer.odin
}

// Enum value from a CSS keyword; enum names map to CSS by replacing _ with -.
@(private)
keyword :: proc($T: typeid, t: []Token) -> (v: T, ok: bool) {
	@(static) table: map[Atom]T
	if len(t) != 1 || t[0].kind != .Ident do return
	if table == nil {
		table = make(map[Atom]T, 32, heap())
		for f in reflect.enum_fields_zipped(T) {
			name, _ := strings.replace_all(strings.to_lower(f.name, context.temp_allocator), "_", "-", context.temp_allocator)
			table[atom(name)] = T(f.value)
		}
	}
	return table[atom_lower(t[0].atom)]
}

@(private = "file")
set_kw :: proc(dst: ^$T, t: []Token) -> bool {
	v := keyword(T, t) or_return
	dst^ = v
	return true
}

@(private = "file")
set_f32 :: proc(ctx: ^Value_Ctx, dst: ^f32, t: []Token) -> bool {
	v := parse_number(ctx, t) or_return
	dst^ = f32(v)
	return true
}

// Fixed pixel value; percentages are rejected.
@(private = "file")
set_px :: proc(ctx: ^Value_Ctx, dst: ^f32, t: []Token) -> bool {
	l := parse_length(ctx, t) or_return
	if len_has_pct(l) do return false
	dst^ = f32(l.px)
	return true
}

@(private = "file")
set_len :: proc(ctx: ^Value_Ctx, dst: ^Length, t: []Token, auto := Length_Kind.Auto) -> bool {
	if len(t) == 1 && t[0].kind == .Ident {
		switch atom_string(atom_lower(t[0].atom)) {
		case "auto", "normal": dst^ = {kind = .Auto}
		case "none": dst^ = {kind = .None}
		case "min-content", "-webkit-min-content": dst^ = {kind = .Min_Content}
		case "max-content", "-webkit-max-content", "intrinsic": dst^ = {kind = .Max_Content}
		case "fit-content", "-webkit-fit-content", "-moz-fit-content": dst^ = {kind = .Fit_Content}
		case "stretch", "-webkit-fill-available": dst^ = pct(100)
		case "content": dst^ = {kind = .Max_Content}
		case: return false
		}
		return true
	}
	l := parse_length(ctx, t) or_return
	dst^ = l
	return true
}

@(private = "file")
apply4 :: proc(ctx: ^Value_Ctx, props: [4]Prop, t: []Token) -> bool {
	parts := split_tokens(t, 0)
	if len(parts) == 0 || len(parts) > 4 do return false
	idx := [4]int{0, len(parts) > 1 ? 1 : 0, len(parts) > 2 ? 2 : 0, len(parts) > 3 ? 3 : len(parts) > 1 ? 1 : 0}
	for p, i in props do if !apply_value(ctx, p, parts[idx[i]]) do return false
	return true
}

@(private = "file")
apply2 :: proc(ctx: ^Value_Ctx, a, b: Prop, t: []Token) -> bool {
	parts := split_tokens(t, 0)
	if len(parts) == 0 || len(parts) > 2 do return false
	return apply_value(ctx, a, parts[0]) && apply_value(ctx, b, parts[len(parts) - 1])
}

@(private = "file")
border_width :: proc(ctx: ^Value_Ctx, dst: ^f32, t: []Token) -> bool {
	if len(t) == 1 && t[0].kind == .Ident {
		switch atom_string(t[0].atom) {
		case "thin": dst^ = 1
		case "medium": dst^ = 3
		case "thick": dst^ = 5
		case: return false
		}
		return true
	}
	return set_px(ctx, dst, t)
}

// width || style || color, for borders and outlines.
@(private = "file")
apply_line :: proc(ctx: ^Value_Ctx, w, st, c: Prop, t: []Token) -> bool {
	reset(ctx, w)
	reset(ctx, st)
	reset(ctx, c)
	if len(t) == 0 do return false
	for part in split_tokens(t, 0) {
		if apply_value(ctx, st, part) || apply_value(ctx, w, part) || apply_value(ctx, c, part) do continue
		return false
	}
	return true
}

@(private = "file")
reset :: proc(ctx: ^Value_Ctx, p: Prop) {copy_prop(ctx.s, &initial_style, p)}

@(private = "file")
set_color :: proc(ctx: ^Value_Ctx, dst: ^Color, t: []Token, flag: Color_Field) -> bool {
	dst^ = parse_color(ctx, t) or_return
	ctx.s.color_set += {flag}
	return true
}

@(private = "file")
svg_paint :: proc(ctx: ^Value_Ctx, dst: ^Svg_Paint, t: []Token) -> bool {
	if is_ident(t, "none") || is_ident(t, "auto") {
		dst^ = {}
		return true
	}
	if is_ident(t, "currentcolor") {
		dst^ = {kind = .Current}
		return true
	}
	dst^ = {parse_color(ctx, t) or_return, .Color}
	return true
}

@(private = "file")
parse_position :: proc(ctx: ^Value_Ctx, dst: ^[2]Length, t: []Token) -> bool {
	parts := split_tokens(t, 0)
	if len(parts) == 0 do return false
	out := [2]Length{pct(50), pct(50)}
	axis := 0
	i := 0
	for i < len(parts) {
		part := parts[i]
		i += 1
		if len(part) == 1 && part[0].kind == .Ident {
			ax, base := axis, 50.0
			switch atom_string(part[0].atom) {
			case "left": ax, base = 0, 0
			case "right": ax, base = 0, 100
			case "top": ax, base = 1, 0
			case "bottom": ax, base = 1, 100
			case "center":
			case: return false
			}
			out[min(ax, 1)] = pct(base)
			// Offset from an edge: "right 4px".
			if len(parts) > 2 && i < len(parts) && base != 50 {
				if off, ok := parse_length(ctx, parts[i]); ok {
					out[ax] = base == 0 ? off : Length{px = -off.px, pct = 1 - off.pct, kind = .Fixed}
					i += 1
				}
			}
			axis = ax == 0 ? 1 : 0
			continue
		}
		if axis > 1 do return false
		out[axis] = parse_length(ctx, part) or_return
		axis += 1
	}
	dst^ = out
	return true
}

@(private = "file")
parse_size :: proc(ctx: ^Value_Ctx, dst: ^Bg_Size, t: []Token) -> bool {
	parts := split_tokens(t, 0)
	if len(parts) == 0 || len(parts) > 2 do return false
	if is_ident(parts[0], "contain") {dst^ = {kind = .Contain}; return true}
	if is_ident(parts[0], "cover") {dst^ = {kind = .Cover}; return true}
	r: Bg_Size
	set_len(ctx, &r.w, parts[0]) or_return
	if len(parts) > 1 do set_len(ctx, &r.h, parts[1]) or_return
	r.kind = r.w.kind == .Auto && r.h.kind == .Auto ? .Auto : .Length
	dst^ = r
	return true
}

@(private = "file")
parse_angle :: proc(ctx: ^Value_Ctx, t: []Token) -> (f64, bool) {return parse_number(ctx, t)}

@(private = "file")
parse_image :: proc(ctx: ^Value_Ctx, t: []Token) -> (img: Image, ok: bool) {
	if len(t) == 1 && t[0].kind == .Url {
		img.url = t[0].atom
		return img, true
	}
	if len(t) == 0 || t[0].kind != .Function do return
	name := atom_string(atom_lower(t[0].atom))
	if strings.has_prefix(name, "-webkit-") do name = name[8:]
	if strings.has_prefix(name, "repeating-") {
		img.repeating = true
		name = name[10:]
	}
	switch name {
	case "linear-gradient": img.kind = .Linear
	case "radial-gradient": img.kind = .Radial
	case "conic-gradient": img.kind = .Conic
	case: return
	}
	parts := split_tokens(group_args(t, 0), ',')
	if len(parts) < 2 do return
	first := 0
	img.angle = math.PI
	if len(parts[0]) > 0 && parts[0][0].kind == .Ident && atom_string(parts[0][0].atom) == "to" {
		for w in parts[0][1:] do switch atom_string(w.atom) {
		case "left": img.corner.x = -1
		case "right": img.corner.x = 1
		case "top": img.corner.y = -1
		case "bottom": img.corner.y = 1
		}
		first = 1
	} else if img.kind == .Linear {
		if a, aok := parse_angle(ctx, parts[0]); aok {
			img.angle = a
			first = 1
		}
	} else if _, cok := parse_color(ctx, split_tokens(parts[0], 0)[0]); !cok {
		first = 1 // shape and position: centered ellipse to the farthest corner
	}
	stops := make([dynamic]Color_Stop, 0, 8, context.temp_allocator)
	for part in parts[first:] {
		pieces := split_tokens(part, 0)
		if len(pieces) == 0 do return
		c := parse_color(ctx, pieces[0]) or_return
		if len(pieces) == 1 do append(&stops, Color_Stop{color = c})
		for piece in pieces[1:] {
			cv := parse_calc(ctx, piece) or_return
			pos := cv.len
			if img.kind == .Conic && cv.number do pos = pct(cv.len.px / (2 * math.PI) * 100)
			append(&stops, Color_Stop{color = c, pos = pos})
		}
	}
	img.stops = intern_list(stops[:])
	return img, true
}

@(private = "file")
parse_images :: proc(ctx: ^Value_Ctx, dst: ^[]Image, t: []Token) -> bool {
	if is_ident(t, "none") {
		dst^ = nil
		return true
	}
	out := make([dynamic]Image, 0, 2, context.temp_allocator)
	for part in split_tokens(t, ',') {
		if is_ident(part, "none") do continue
		append(&out, parse_image(ctx, part) or_return)
	}
	dst^ = intern_list(out[:])
	return true
}

@(private = "file")
parse_shadows :: proc(ctx: ^Value_Ctx, dst: ^[]Shadow, t: []Token) -> bool {
	if is_ident(t, "none") {
		dst^ = nil
		return true
	}
	out := make([dynamic]Shadow, 0, 4, context.temp_allocator)
	for part in split_tokens(t, ',') {
		s := Shadow{color = ctx.s.color}
		n := 0
		for piece in split_tokens(part, 0) {
			if is_ident(piece, "inset") {
				s.inset = true
			} else if is_ident(piece, "none") {
				n = 2
				s.color = {}
			} else if l, ok := parse_length(ctx, piece); ok {
				switch n {
				case 0: s.x = f32(l.px)
				case 1: s.y = f32(l.px)
				case 2: s.blur = f32(l.px)
				case 3: s.spread = f32(l.px)
				case: return false
				}
				n += 1
			} else {
				s.color = parse_color(ctx, piece) or_return
			}
		}
		if n < 2 do return false
		append(&out, s)
	}
	dst^ = intern_list(out[:])
	return true
}

@(private)
parse_transform :: proc(ctx: ^Value_Ctx, dst: ^Transform, t: []Token) -> bool {
	r: Transform
	if is_ident(t, "none") {
		dst^ = r
		return true
	}
	i := 0
	for i < len(t) {
		if t[i].kind != .Function || int(r.n) >= len(r.ops) do return false
		args := split_tokens(group_args(t, i), ',')
		name := atom_string(t[i].atom)
		op: Transform_Op
		len_arg :: proc(ctx: ^Value_Ctx, op: ^Transform_Op, axis: int, a: []Token) -> bool {
			l := parse_length(ctx, a) or_return
			// Non-linear percentages have no fixed form here; `translate` supports them.
			op.v[axis] = f32(l.px)
			op.pct[axis] = l.pct
			return l.kind == .Fixed
		}
		nums: [16]f64
		number := true
		for a, k in args {
			if k >= 16 do return false
			v, ok := parse_fraction(ctx, a)
			nums[k] = v
			if !ok do number = false
		}
		switch name {
		case "translate", "translate3d", "translateX", "translateY":
			op.kind = .Translate
			if name == "translateY" {
				len_arg(ctx, &op, 1, args[0]) or_return
			} else {
				len_arg(ctx, &op, 0, args[0]) or_return
				if len(args) > 1 do len_arg(ctx, &op, 1, args[1]) or_return
			}
		case "translateZ", "perspective", "rotateX", "rotateY":
			i = group_end(t, i)
			continue
		case "scale", "scale3d", "scaleX", "scaleY":
			if !number do return false
			op.kind = .Scale
			op.v = {f32(nums[0]), f32(len(args) > 1 ? nums[1] : nums[0]), 0, 0, 0, 0}
			if name == "scaleX" do op.v[1] = 1
			if name == "scaleY" do op.v = {1, f32(nums[0]), 0, 0, 0, 0}
		case "rotate", "rotateZ":
			if !number do return false
			op.kind = .Rotate
			op.v[0] = f32(nums[0])
		case "skew", "skewX", "skewY":
			if !number do return false
			op.kind = .Skew
			if name == "skewY" do op.v[1] = f32(nums[0])
			else do op.v[0], op.v[1] = f32(nums[0]), f32(nums[1])
		case "matrix":
			if !number || len(args) != 6 do return false
			op.kind = .Matrix
			for k in 0 ..< 6 do op.v[k] = f32(nums[k])
		case "matrix3d":
			if !number || len(args) != 16 do return false
			op.kind = .Matrix
			op.v = {f32(nums[0]), f32(nums[1]), f32(nums[4]), f32(nums[5]), f32(nums[12]), f32(nums[13])}
		case: return false
		}
		r.ops[r.n] = op
		r.n += 1
		i = group_end(t, i)
	}
	dst^ = r
	return true
}

@(private = "file")
parse_track_size :: proc(ctx: ^Value_Ctx, t: []Token) -> (r: Track_Size, ok: bool) {
	if len(t) == 1 {
		if t[0].kind == .Ident do switch atom_string(t[0].atom) {
		case "auto": return {kind = .Auto}, true
		case "min-content": return {kind = .Min_Content}, true
		case "max-content": return {kind = .Max_Content}, true
		case: return
		}
		if t[0].kind == .Number && t[0].unit == .Fr do return {kind = .Fr, fr = t[0].num}, true
	}
	l := parse_length(ctx, t) or_return
	return {kind = .Length, len = l}, true
}

@(private = "file")
parse_tracks :: proc(ctx: ^Value_Ctx, t: []Token, out: ^[dynamic]Track) -> bool {
	name: Atom
	for part in split_tokens(t, 0) {
		if part[0].kind == .Open && part[0].ch == '[' {
			if len(part) > 1 do name = part[1].atom
			continue
		}
		tr: Track
		tr.name = name
		name = 0
		if part[0].kind == .Function {
			args := split_tokens(group_args(part, 0), ',')
			switch atom_string(part[0].atom) {
			case "minmax":
				if len(args) != 2 do return false
				tr.min = parse_track_size(ctx, args[0]) or_return
				tr.max = parse_track_size(ctx, args[1]) or_return
				if tr.min.kind == .Fr do return false
				append(out, tr)
				continue
			case "fit-content":
				tr.is_fit = true
				tr.fit = parse_length(ctx, args[0]) or_return
				tr.max.kind = .Max_Content
				append(out, tr)
				continue
			case "repeat":
				if len(args) < 2 || len(args[0]) != 1 do return false
				rest := part[1 + len(args[0]) + 1:len(part) - 1]
				first := len(out)
				if args[0][0].kind == .Number {
					for _ in 0 ..< clamp(int(args[0][0].num), 1, 10000) do parse_tracks(ctx, rest, out) or_return
				} else {
					parse_tracks(ctx, rest, out) or_return
					fill := atom_string(args[0][0].atom) == "auto-fill"
					for k in first ..< len(out) do if fill {out[k].auto_fill = true} else {out[k].auto_fit = true}
				}
				continue
			}
		}
		v := parse_track_size(ctx, part) or_return
		tr.max = v
		if v.kind != .Fr do tr.min = v
		append(out, tr)
	}
	return true
}

@(private = "file")
set_tracks :: proc(ctx: ^Value_Ctx, dst: ^Track_List, t: []Token) -> bool {
	dst^ = {}
	if is_ident(t, "none") do return true
	if len(t) > 0 && t[0].kind == .Ident && atom_string(t[0].atom) == "subgrid" {
		dst.subgrid = true
		return true
	}
	out := make([dynamic]Track, 0, 8, context.temp_allocator)
	parse_tracks(ctx, t, &out) or_return
	dst.tracks = intern_list(out[:])
	return true
}

@(private = "file")
set_areas :: proc(dst: ^Area_Map, t: []Token) -> bool {
	dst^ = {}
	if is_ident(t, "none") do return true
	out := make([dynamic]Area, 0, 8, context.temp_allocator)
	for row, r in t {
		if row.kind != .String do return false
		cols := strings.fields(atom_string(row.atom), context.temp_allocator)
		dst.cols = max(dst.cols, i32(len(cols)))
		next_col: for name, c in cols {
			if name[0] == '.' do continue
			id := atom(name)
			for &a in out do if a.name == id {
				a.r1 = max(a.r1, i32(r + 1))
				a.c0 = min(a.c0, i32(c))
				a.c1 = max(a.c1, i32(c + 1))
				continue next_col
			}
			append(&out, Area{id, i32(r), i32(c), i32(r + 1), i32(c + 1)})
		}
	}
	dst.rows = i32(len(t))
	dst.areas = intern_list(out[:])
	return true
}

@(private = "file")
set_grid_line :: proc(dst: ^Grid_Line, t: []Token) -> bool {
	r: Grid_Line
	if is_ident(t, "auto") {
		dst^ = r
		return true
	}
	for x in t do #partial switch x.kind {
	case .Ident:
		if atom_string(x.atom) == "span" {
			r.kind = .Span
			if r.n == 0 do r.n = 1
		} else {
			r.name = x.atom
			if r.kind == .Auto do r.kind = .Name
		}
	case .Number:
		r.n = i32(x.num)
		if r.kind != .Span do r.kind = .Line
	case: return false
	}
	dst^ = r
	return r.kind != .Auto
}

@(private = "file")
set_grid_pair :: proc(a, b: ^Grid_Line, t: []Token) -> bool {
	parts := split_tokens(t, '/')
	if len(parts) == 0 do return false
	set_grid_line(a, parts[0]) or_return
	if len(parts) > 1 do return set_grid_line(b, parts[1])
	b^ = a.kind == .Name ? a^ : {}
	return true
}

@(private = "file")
parse_easing :: proc(ctx: ^Value_Ctx, t: []Token) -> (e: Easing, ok: bool) {
	if len(t) == 0 do return
	e.kind = .Bezier
	if len(t) == 1 {
		if t[0].kind != .Ident do return
		switch atom_string(t[0].atom) {
		case "linear": e.kind = .Linear
		case "ease": e.p = {0.25, 0.1, 0.25, 1}
		case "ease-in": e.p = {0.42, 0, 1, 1}
		case "ease-out": e.p = {0, 0, 0.58, 1}
		case "ease-in-out": e.p = {0.42, 0, 0.58, 1}
		case "step-start": e = {kind = .Steps, steps = 1, pos = .Start}
		case "step-end": e = {kind = .Steps, steps = 1, pos = .End}
		case: return
		}
		return e, true
	}
	if t[0].kind != .Function do return
	args := split_tokens(group_args(t, 0), ',')
	switch atom_string(t[0].atom) {
	case "cubic-bezier":
		if len(args) != 4 do return
		for a, i in args do e.p[i] = parse_number(ctx, a) or_return
		return e, true
	case "steps":
		if len(args) == 0 do return
		e = {kind = .Steps}
		e.steps = max(1, i32(parse_number(ctx, args[0]) or_return))
		if len(args) > 1 && len(args[1]) == 1 do switch atom_string(args[1][0].atom) {
		case "start", "jump-start": e.pos = .Start
		case "jump-none": e.pos = .None
		case "jump-both": e.pos = .Both
		}
		return e, true
	}
	return
}

@(private)
easing_parse :: proc(s: string) -> Easing {
	st := initial_style
	ctx := Value_Ctx{s = &st, parent = &st, font_size = 16}
	e, ok := parse_easing(&ctx, css_tokenize(s))
	return ok ? e : Easing{kind = .Linear}
}

@(private = "file")
EASE :: Easing{kind = .Bezier, p = {0.25, 0.1, 0.25, 1}}

@(private = "file")
is_time :: proc(t: []Token) -> bool {
	return len(t) == 1 && t[0].kind == .Number && (t[0].unit == .S || t[0].unit == .Ms) || len(t) > 1 && atom_string(t[0].atom) == "calc"
}

@(private = "file")
parse_transitions :: proc(ctx: ^Value_Ctx, dst: ^[]Transition, t: []Token) -> bool {
	dst^ = nil
	if is_ident(t, "none") do return true
	out := make([dynamic]Transition, 0, 4, context.temp_allocator)
	for part in split_tokens(t, ',') {
		tr := Transition{easing = EASE, all = true}
		times := 0
		skip := false
		for piece in split_tokens(part, 0) {
			if e, ok := parse_easing(ctx, piece); ok {
				tr.easing = e
			} else if is_time(piece) {
				v := parse_number(ctx, piece) or_return
				if times == 0 do tr.duration = v
				else do tr.delay = v
				times += 1
			} else if len(piece) == 1 && piece[0].kind == .Ident {
				if atom_string(piece[0].atom) == "all" do continue
				tr.all = false
				tr.prop = prop_from_atom(piece[0].atom)
				if tr.prop == .None || tr.prop == .Ignored do skip = true
			} else do return false
		}
		if !skip do append(&out, tr)
	}
	dst^ = intern_list(out[:])
	return true
}

@(private = "file")
parse_animations :: proc(ctx: ^Value_Ctx, dst: ^[]Anim_Spec, t: []Token) -> bool {
	dst^ = nil
	if is_ident(t, "none") do return true
	out := make([dynamic]Anim_Spec, 0, 2, context.temp_allocator)
	for part in split_tokens(t, ',') {
		a := Anim_Spec{easing = EASE, iterations = 1}
		times := 0
		for piece in split_tokens(part, 0) {
			if e, ok := parse_easing(ctx, piece); ok {
				a.easing = e
				continue
			}
			if is_time(piece) {
				v := parse_number(ctx, piece) or_return
				if times == 0 do a.duration = v
				else do a.delay = v
				times += 1
				continue
			}
			if v, ok := parse_number(ctx, piece); ok {
				a.iterations = v
				continue
			}
			if len(piece) != 1 || piece[0].kind != .Ident && piece[0].kind != .String do return false
			switch atom_string(piece[0].atom) {
			case "infinite": a.iterations = math.INF_F64
			case "normal": a.direction = .Normal
			case "reverse": a.direction = .Reverse
			case "alternate": a.direction = .Alternate
			case "alternate-reverse": a.direction = .Alternate_Reverse
			case "forwards": a.fill = .Forwards
			case "backwards": a.fill = .Backwards
			case "both": a.fill = .Both
			case "running": a.paused = false
			case "paused": a.paused = true
			case "none": a.name = 0
			case: a.name = piece[0].atom
			}
		}
		append(&out, a)
	}
	dst^ = intern_list(out[:])
	return true
}

// transition-* and animation-* longhands edit the parsed lists; the i-th value applies to the i-th entry (cyclic).
@(private = "file")
edit_transitions :: proc(ctx: ^Value_Ctx, p: Prop, t: []Token) -> bool {
	parts := split_tokens(t, ',')
	if len(parts) == 0 do return false
	src := ctx.s.transitions
	n := p == .Transition_Property ? len(parts) : max(len(src), 1)
	if p == .Transition_Property && is_ident(t, "none") {
		ctx.s.transitions = nil
		return true
	}
	out := make([]Transition, n, context.temp_allocator)
	for &o, i in out {
		o = len(src) > 0 ? src[i % len(src)] : Transition{easing = EASE, all = true}
		part := parts[i % len(parts)]
		#partial switch p {
		case .Transition_Property:
			o.all = b32(is_ident(part, "all"))
			o.prop = o.all || len(part) != 1 ? .None : prop_from_atom(part[0].atom)
		case .Transition_Duration: o.duration = parse_number(ctx, part) or_return
		case .Transition_Delay: o.delay = parse_number(ctx, part) or_return
		case .Transition_Timing_Function: o.easing = parse_easing(ctx, part) or_return
		}
	}
	ctx.s.transitions = intern_list(out)
	return true
}

@(private = "file")
edit_animations :: proc(ctx: ^Value_Ctx, p: Prop, t: []Token) -> bool {
	parts := split_tokens(t, ',')
	if len(parts) == 0 do return false
	src := ctx.s.animations
	n := p == .Animation_Name ? len(parts) : max(len(src), 1)
	if p == .Animation_Name && is_ident(t, "none") {
		ctx.s.animations = nil
		return true
	}
	out := make([]Anim_Spec, n, context.temp_allocator)
	for &o, i in out {
		o = len(src) > 0 ? src[i % len(src)] : Anim_Spec{easing = EASE, iterations = 1}
		part := parts[i % len(parts)]
		#partial switch p {
		case .Animation_Name: o.name = len(part) == 1 ? part[0].atom : 0
		case .Animation_Duration: o.duration = parse_number(ctx, part) or_return
		case .Animation_Delay: o.delay = parse_number(ctx, part) or_return
		case .Animation_Timing_Function: o.easing = parse_easing(ctx, part) or_return
		case .Animation_Iteration_Count: o.iterations = is_ident(part, "infinite") ? math.INF_F64 : parse_number(ctx, part) or_return
		case .Animation_Direction: o.direction = keyword(Anim_Direction, part) or_return
		case .Animation_Fill_Mode: o.fill = keyword(Fill_Mode, part) or_return
		case .Animation_Play_State: o.paused = b8(is_ident(part, "paused"))
		}
	}
	ctx.s.animations = intern_list(out)
	return true
}

@(private = "file")
parse_content :: proc(ctx: ^Value_Ctx, t: []Token) -> bool {
	s := ctx.s
	s.content = nil
	s.content_mode = .Normal
	if is_ident(t, "normal") do return true
	if is_ident(t, "none") {
		s.content_mode = .None
		return true
	}
	out := make([dynamic]Content_Piece, 0, 4, context.temp_allocator)
	i := 0
	for i < len(t) {
		#partial switch t[i].kind {
		case .String: append(&out, Content_Piece{atom = t[i].atom})
		case .Url: append(&out, Content_Piece{atom = t[i].atom, kind = .Url})
		case .Function:
			args := group_args(t, i)
			if atom_string(t[i].atom) != "attr" || len(args) == 0 do return false
			append(&out, Content_Piece{atom = args[0].atom, kind = .Attr})
		case .Delim: if t[i].ch == '/' {i = len(t); continue}
		case: return false
		}
		i = group_end_or_next(t, i)
	}
	s.content = intern_list(out[:])
	s.content_mode = .List
	return true
}

@(private = "file")
group_end_or_next :: proc(t: []Token, i: int) -> int {return t[i].kind == .Function || t[i].kind == .Open ? group_end(t, i) : i + 1}

@(private = "file")
parse_cursor :: proc(t: []Token) -> (c: gfx.Cursor, auto, ok: bool) {
	parts := split_tokens(t, ',')
	if len(parts) == 0 || len(parts[len(parts) - 1]) != 1 do return
	switch atom_string(atom_lower(parts[len(parts) - 1][0].atom)) {
	case "auto": return .Default, true, true
	case "default", "context-menu", "help", "cell": c = .Default
	case "pointer": c = .Pointer
	case "text": c = .Text
	case "vertical-text": c = .Vertical_Text
	case "crosshair": c = .Crosshair
	case "move", "all-scroll": c = .Move
	case "grab", "-webkit-grab": c = .Grab
	case "grabbing", "-webkit-grabbing": c = .Grabbing
	case "not-allowed", "no-drop": c = .Not_Allowed
	case "col-resize", "ew-resize", "e-resize", "w-resize": c = .Col_Resize
	case "row-resize", "ns-resize", "n-resize", "s-resize": c = .Row_Resize
	case "nwse-resize", "nw-resize", "se-resize": c = .Nwse_Resize
	case "nesw-resize", "ne-resize", "sw-resize": c = .Nesw_Resize
	case "copy": c = .Copy
	case "alias": c = .Alias
	case "wait", "progress": c = .Wait
	case "none": c = .None
	case "-webkit-image-set", "zoom-in", "zoom-out": c = .Pointer
	case: return
	}
	return c, false, true
}

@(private = "file")
parse_deco :: proc(ctx: ^Value_Ctx, p: Prop, t: []Token) -> bool {
	d := &ctx.s.own_deco
	if p == .Text_Decoration || p == .Text_Decoration_Line do d.lines = {}
	if p == .Text_Decoration do d^ = {current = true}
	for piece in split_tokens(t, 0) {
		if len(piece) == 1 && piece[0].kind == .Ident {
			known := true
			switch atom_string(piece[0].atom) {
			case "none", "auto", "from-font": continue
			case "underline": d.lines += {.Underline}
			case "line-through": d.lines += {.Line_Through}
			case "overline": d.lines += {.Overline}
			case "solid": d.style = .Solid
			case "dashed": d.style = .Dashed
			case "dotted": d.style = .Dotted
			case "double": d.style = .Double
			case "wavy": d.style = .Wavy
			case: known = false
			}
			if known do continue
		}
		if l, ok := parse_length(ctx, piece); ok {
			d.thickness = f32(l.px)
			continue
		}
		d.color = parse_color(ctx, piece) or_return
		d.current = is_ident(piece, "currentcolor")
	}
	return true
}

@(private = "file")
parse_families :: proc(dst: ^[]Atom, t: []Token) -> bool {
	out := make([dynamic]Atom, 0, 8, context.temp_allocator)
	for part in split_tokens(t, ',') {
		if len(part) == 0 do continue
		if len(part) == 1 {
			if part[0].kind != .Ident && part[0].kind != .String do return false
			append(&out, part[0].atom)
			continue
		}
		b := strings.builder_make(context.temp_allocator)
		for x, i in part {
			if x.kind != .Ident do return false
			if i > 0 do strings.write_byte(&b, ' ')
			strings.write_string(&b, atom_string(x.atom))
		}
		append(&out, atom(strings.to_string(b)))
	}
	if len(out) == 0 do return false
	dst^ = intern_list(out[:])
	return true
}

@(private = "file")
parse_background :: proc(ctx: ^Value_Ctx, t: []Token) -> bool {
	for p in shorthand_longhands(.Background) do reset(ctx, p)
	images := make([dynamic]Image, 0, 2, context.temp_allocator)
	layers := split_tokens(t, ',')
	for layer in layers {
		slashed := split_tokens(layer, '/')
		if len(slashed) == 0 do return false
		pos := make([dynamic]Token, 0, 4, context.temp_allocator)
		boxes := 0
		for half, h in slashed {
			for piece, i in split_tokens(half, 0) {
				if h == 1 && i < 2 {
					if i == 0 {
						all := split_tokens(half, 0)
						two := len(all) > 1 && parse_size(ctx, &ctx.s.bg_size, half[:len(all[0]) + len(all[1])])
						if !two do parse_size(ctx, &ctx.s.bg_size, all[0]) or_return
					}
					if _, ok := parse_length(ctx, piece); ok || is_ident(piece, "auto") || is_ident(piece, "contain") || is_ident(piece, "cover") do continue
				}
				if is_ident(piece, "none") do continue
				if img, ok := parse_image(ctx, piece); ok {
					append(&images, img)
					continue
				}
				if r, ok := keyword(Bg_Repeat, piece); ok {
					ctx.s.bg_repeat = r
					continue
				}
				if a, ok := keyword(Box_Area, piece); ok {
					if boxes == 0 do ctx.s.bg_origin = a
					ctx.s.bg_clip = a
					boxes += 1
					continue
				}
				if is_ident(piece, "scroll") || is_ident(piece, "fixed") || is_ident(piece, "local") do continue
				if c, ok := parse_color(ctx, piece); ok {
					ctx.s.bg_color = c
					continue
				}
				append(&pos, ..piece)
			}
		}
		if len(pos) > 0 do parse_position(ctx, &ctx.s.bg_pos, pos[:]) or_return
	}
	ctx.s.bg_image = intern_list(images[:])
	return true
}

@(private = "file")
parse_mask :: proc(ctx: ^Value_Ctx, t: []Token) -> bool {
	saved := ctx.s^
	parse_background(ctx, t) or_return
	s := ctx.s
	img, size, pos, rep := s.bg_image, s.bg_size, s.bg_pos, s.bg_repeat
	s.bg_color, s.bg_image, s.bg_size, s.bg_pos = saved.bg_color, saved.bg_image, saved.bg_size, saved.bg_pos
	s.bg_repeat, s.bg_clip, s.bg_origin = saved.bg_repeat, saved.bg_clip, saved.bg_origin
	s.mask_image, s.mask_size, s.mask_pos, s.mask_repeat = img, size, pos, rep
	return true
}

@(private = "file")
set_align :: proc(dst: ^Align, t: []Token) -> bool {
	// "first baseline", "safe center", "unsafe end": the last word decides.
	if len(t) == 0 do return false
	return set_kw(dst, t[len(t) - 1:])
}

// Applies one declaration whose var() references are already replaced. False = invalid; `s` keeps its old value for longhands.
@(private)
apply_value :: proc(ctx: ^Value_Ctx, p: Prop, t: []Token) -> bool {
	s := ctx.s
	if len(t) == 0 && p != .Content do return false
	#partial switch p {
	case .Ignored: return true
	case .Color:
		if is_ident(t, "currentcolor") {
			s.color = ctx.parent.color
			return true
		}
		saved := s.color
		s.color = ctx.parent.color
		c, ok := parse_color(ctx, t)
		s.color = ok ? c : saved
		return ok
	case .Caret_Color: return svg_paint(ctx, &s.caret_color, t)
	case .Fill: return svg_paint(ctx, &s.fill, t)
	case .Stroke: return svg_paint(ctx, &s.stroke, t)
	case .Stroke_Width:
		if v, ok := parse_number(ctx, t); ok {
			s.stroke_width = f32(v)
			return true
		}
		return set_px(ctx, &s.stroke_width, t)
	case .Font_Size:
		if len(t) == 1 && t[0].kind == .Ident {
			size: f32
			switch atom_string(t[0].atom) {
			case "xx-small": size = 9
			case "x-small": size = 10
			case "small": size = 13
			case "medium": size = 16
			case "large": size = 18
			case "x-large": size = 24
			case "xx-large": size = 32
			case "smaller": size = ctx.parent.font_size / 1.2
			case "larger": size = ctx.parent.font_size * 1.2
			case: return false
			}
			s.font_size = size
			return true
		}
		em := ctx.font_size
		ctx.font_size = f64(ctx.parent.font_size)
		l, ok := parse_length(ctx, t)
		ctx.font_size = em
		if !ok do return false
		s.font_size = f32(max(0, len_resolve(l, f64(ctx.parent.font_size))))
		return true
	case .Font_Family: return parse_families(&s.font_family, t)
	case .Font_Feature_Settings, .Font_Variation_Settings:
		v := is_ident(t, "normal") || is_ident(t, "none") ? Atom(0) : atom(css_tokens_to_string(t))
		if p == .Font_Feature_Settings do s.font_features = v
		else do s.font_variations = v
		return true
	case .Line_Height:
		if is_ident(t, "normal") {
			s.line_height = {}
			return true
		}
		v := parse_calc(ctx, t) or_return
		if v.number do s.line_height = {v.len.px, .Number}
		else do s.line_height = {len_resolve(v.len, ctx.font_size), .Px}
		return true
	case .Letter_Spacing, .Word_Spacing:
		dst := p == .Letter_Spacing ? &s.letter_spacing : &s.word_spacing
		if is_ident(t, "normal") {
			dst^ = 0
			return true
		}
		return set_px(ctx, dst, t)
	case .Font_Weight:
		if len(t) == 1 && t[0].kind == .Ident {
			switch atom_string(t[0].atom) {
			case "normal": s.font_weight = 400
			case "bold": s.font_weight = 700
			case "bolder": s.font_weight = ctx.parent.font_weight < 350 ? 400 : ctx.parent.font_weight < 550 ? 700 : 900
			case "lighter": s.font_weight = ctx.parent.font_weight < 550 ? 100 : ctx.parent.font_weight < 750 ? 400 : 700
			case: return false
			}
			return true
		}
		v := parse_number(ctx, t) or_return
		s.font_weight = i32(clamp(v, 1, 1000))
		return true
	case .Tab_Size:
		if set_f32(ctx, &s.tab_size, t) do return true
		l := parse_length(ctx, t) or_return
		s.tab_size = -f32(l.px) // negative = pixels
		return true
	case .Text_Indent: return set_len(ctx, &s.text_indent, t)
	case .Font_Style:
		if is_ident(t[:1], "oblique") {
			s.font_style = .Italic
			return true
		}
		return set_kw(&s.font_style, t)
	case .Font_Variant_Numeric:
		s.tabular_nums = false
		for x in t do if x.kind == .Ident && atom_string(x.atom) == "tabular-nums" do s.tabular_nums = true
		return true
	case .Text_Align:
		if is_ident(t, "-webkit-center") {
			s.text_align = .Center
			return true
		}
		return set_kw(&s.text_align, t)
	case .Text_Transform: return set_kw(&s.text_transform, t)
	case .White_Space: return set_kw(&s.white_space, t)
	case .Word_Break:
		if is_ident(t, "auto-phrase") do return true
		return set_kw(&s.word_break, t)
	case .Overflow_Wrap: return set_kw(&s.overflow_wrap, t)
	case .Direction: return set_kw(&s.direction, t)
	case .Visibility: return set_kw(&s.visibility, t)
	case .Cursor:
		c, auto, ok := parse_cursor(t)
		if !ok do return false
		s.cursor, s.cursor_auto = c, auto
		return true
	case .Pointer_Events: return set_kw(&s.pointer_events, t)
	case .User_Select: return set_kw(&s.user_select, t)
	case .List_Style_Type: return set_kw(&s.list_style, t)
	case .Image_Rendering: return set_kw(&s.image_rendering, t)
	case .Color_Scheme:
		s.scheme_light, s.scheme_dark = false, false
		for x in t do switch atom_string(x.atom) {
		case "light": s.scheme_light = true
		case "dark": s.scheme_dark = true
		case "normal": s.scheme_light = true
		}
		return true
	case .Border_Spacing: return set_px(ctx, &s.border_spacing, split_tokens(t, 0)[0])
	case .Border_Collapse: s.border_collapse = b8(is_ident(t, "collapse")); return true
	case .Fill_Rule: s.fill_even_odd = b8(is_ident(t, "evenodd")); return true
	case .Text_Decoration, .Text_Decoration_Line, .Text_Decoration_Color, .Text_Decoration_Style, .Text_Decoration_Thickness:
		return parse_deco(ctx, p, t)
	case .Display:
		if is_ident(t, "-webkit-box") || is_ident(t, "-webkit-flex") {
			s.display = .Flex
			return true
		}
		return set_kw(&s.display, t)
	case .Position:
		if is_ident(t, "-webkit-sticky") {
			s.position = .Sticky
			return true
		}
		return set_kw(&s.position, t)
	case .Float: return set_kw(&s.float, t)
	case .Clear: return set_kw(&s.clear, t)
	case .Box_Sizing: return set_kw(&s.box_sizing, t)
	case .Overflow_X, .Overflow_Y:
		dst := p == .Overflow_X ? &s.overflow_x : &s.overflow_y
		if is_ident(t, "overlay") {
			dst^ = .Auto
			return true
		}
		return set_kw(dst, t)
	case .Unicode_Bidi: return set_kw(&s.unicode_bidi, t)
	case .Z_Index:
		if is_ident(t, "auto") {
			s.z_auto, s.z_index = true, 0
			return true
		}
		v := parse_number(ctx, t) or_return
		s.z_auto, s.z_index = false, i32(clamp(v, f64(min(i32)), f64(max(i32))))
		return true
	case .Width: return set_len(ctx, &s.width, t)
	case .Height: return set_len(ctx, &s.height, t)
	case .Min_Width: return set_len(ctx, &s.min_width, t)
	case .Min_Height: return set_len(ctx, &s.min_height, t)
	case .Max_Width: return set_len(ctx, &s.max_width, t)
	case .Max_Height: return set_len(ctx, &s.max_height, t)
	case .Top, .Right, .Bottom, .Left: return set_len(ctx, &s.inset[int(p) - int(Prop.Top)], t)
	case .Margin_Top, .Margin_Right, .Margin_Bottom, .Margin_Left: return set_len(ctx, &s.margin[int(p) - int(Prop.Margin_Top)], t)
	case .Padding_Top, .Padding_Right, .Padding_Bottom, .Padding_Left:
		l := parse_length(ctx, t) or_return
		if l.kind == .Fixed && l.px < 0 && l.pct == 0 do return false
		s.padding[int(p) - int(Prop.Padding_Top)] = l
		return true
	case .Border_Top_Width, .Border_Right_Width, .Border_Bottom_Width, .Border_Left_Width:
		return border_width(ctx, &s.border_width[int(p) - int(Prop.Border_Top_Width)], t)
	case .Border_Top_Style, .Border_Right_Style, .Border_Bottom_Style, .Border_Left_Style:
		dst := &s.border_style[int(p) - int(Prop.Border_Top_Style)]
		if is_ident(t, "groove") || is_ident(t, "ridge") || is_ident(t, "inset") || is_ident(t, "outset") {
			dst^ = .Solid
			return true
		}
		return set_kw(dst, t)
	case .Border_Top_Color, .Border_Right_Color, .Border_Bottom_Color, .Border_Left_Color:
		i := int(p) - int(Prop.Border_Top_Color)
		return set_color(ctx, &s.border_color[i], t, Color_Field(i))
	case .Border_Top_Left_Radius, .Border_Top_Right_Radius, .Border_Bottom_Right_Radius, .Border_Bottom_Left_Radius:
		parts := split_tokens(t, 0)
		return set_len(ctx, &s.radius[int(p) - int(Prop.Border_Top_Left_Radius)], parts[0])
	case .Outline_Color:
		if is_ident(t, "auto") || is_ident(t, "invert") do return true
		return set_color(ctx, &s.outline_color, t, .Outline)
	case .Outline_Width: return border_width(ctx, &s.outline_width, t)
	case .Outline_Offset: return set_px(ctx, &s.outline_offset, t)
	case .Outline_Style:
		if is_ident(t, "auto") {
			s.outline_style = .Solid
			return true
		}
		return set_kw(&s.outline_style, t)
	case .Background_Color:
		c := parse_color(ctx, t) or_return
		s.bg_color = c
		return true
	case .Background_Image: return parse_images(ctx, &s.bg_image, t)
	case .Background_Size: return parse_size(ctx, &s.bg_size, split_tokens(t, ',')[0])
	case .Background_Position: return parse_position(ctx, &s.bg_pos, split_tokens(t, ',')[0])
	case .Background_Repeat, .Mask_Repeat:
		dst := p == .Background_Repeat ? &s.bg_repeat : &s.mask_repeat
		first := split_tokens(split_tokens(t, ',')[0], 0)
		if len(first) == 2 {
			a, b := is_ident(first[0], "repeat"), is_ident(first[1], "repeat")
			dst^ = a && b ? .Repeat : a ? .Repeat_X : b ? .Repeat_Y : .No_Repeat
			return true
		}
		return set_kw(dst, first[0])
	case .Background_Clip: return set_kw(&s.bg_clip, split_tokens(t, ',')[0])
	case .Background_Origin: return set_kw(&s.bg_origin, split_tokens(t, ',')[0])
	case .Mask_Image: return parse_images(ctx, &s.mask_image, t)
	case .Mask_Size: return parse_size(ctx, &s.mask_size, split_tokens(t, ',')[0])
	case .Mask_Position: return parse_position(ctx, &s.mask_pos, split_tokens(t, ',')[0])
	case .Box_Shadow: return parse_shadows(ctx, &s.shadows, t)
	case .Opacity, .Fill_Opacity, .Stroke_Opacity:
		v := f32(clamp(parse_fraction(ctx, t) or_return, 0, 1))
		if p == .Opacity do s.opacity = v
		else if p == .Fill_Opacity do s.fill_opacity = v
		else do s.stroke_opacity = v
		return true
	case .Transform: return parse_transform(ctx, &s.transform, t)
	case .Translate:
		if is_ident(t, "none") {
			reset(ctx, p)
			return true
		}
		parts := split_tokens(t, 0)
		r := [2]Length{px(0), px(0)}
		for part, i in parts do if i < 2 do r[i] = parse_length(ctx, part) or_return
		s.translate = r
		return true
	case .Scale:
		if is_ident(t, "none") {
			s.scale = {1, 1}
			return true
		}
		parts := split_tokens(t, 0)
		a := f32(parse_fraction(ctx, parts[0]) or_return)
		b := a
		if len(parts) > 1 do b = f32(parse_fraction(ctx, parts[1]) or_return)
		s.scale = {a, b}
		return true
	case .Rotate:
		if is_ident(t, "none") {
			s.rotate = 0
			return true
		}
		return set_f32(ctx, &s.rotate, t)
	case .Transform_Origin: return parse_position(ctx, &s.origin, t)
	case .Flex_Direction: return set_kw(&s.flex_direction, t)
	case .Flex_Wrap: return set_kw(&s.flex_wrap, t)
	case .Justify_Content: return set_align(&s.justify_content, t)
	case .Align_Content: return set_align(&s.align_content, t)
	case .Align_Items: return set_align(&s.align_items, t)
	case .Align_Self: return set_align(&s.align_self, t)
	case .Justify_Items: return set_align(&s.justify_items, t)
	case .Justify_Self: return set_align(&s.justify_self, t)
	case .Flex_Grow: return set_f32(ctx, &s.flex_grow, t)
	case .Flex_Shrink: return set_f32(ctx, &s.flex_shrink, t)
	case .Flex_Basis: return set_len(ctx, &s.flex_basis, t)
	case .Order: s.order = i32(parse_number(ctx, t) or_return); return true
	case .Row_Gap, .Column_Gap:
		dst := p == .Row_Gap ? &s.row_gap : &s.column_gap
		if is_ident(t, "normal") {
			dst^ = px(0)
			return true
		}
		return set_len(ctx, dst, t)
	case .Grid_Template_Columns: return set_tracks(ctx, &s.grid_cols, t)
	case .Grid_Template_Rows: return set_tracks(ctx, &s.grid_rows, t)
	case .Grid_Auto_Columns, .Grid_Auto_Rows:
		out := make([dynamic]Track, 0, 4, context.temp_allocator)
		parse_tracks(ctx, t, &out) or_return
		if p == .Grid_Auto_Columns do s.grid_auto_cols = intern_list(out[:])
		else do s.grid_auto_rows = intern_list(out[:])
		return true
	case .Grid_Template_Areas: return set_areas(&s.grid_areas, t)
	case .Grid_Row_Start, .Grid_Column_Start, .Grid_Row_End, .Grid_Column_End:
		return set_grid_line(&s.grid_line[int(p) - int(Prop.Grid_Row_Start)], t)
	case .Grid_Auto_Flow:
		s.grid_flow_column, s.grid_dense = false, false
		for x in t do switch atom_string(x.atom) {
		case "column": s.grid_flow_column = true
		case "dense": s.grid_dense = true
		}
		return true
	case .Vertical_Align:
		s.vertical_len = 0
		if set_kw(&s.vertical_align, t) do return true
		l := parse_length(ctx, t) or_return
		s.vertical_align = .Length
		s.vertical_len = f32(len_resolve(l, line_height_px(ctx.doc, s)))
		return true
	case .Text_Overflow: return set_kw(&s.text_overflow, split_tokens(t, 0)[0])
	case .Content: return parse_content(ctx, t)
	case .Contain:
		s.contain = {}
		for x in t do switch atom_string(x.atom) {
		case "strict": s.contain += {.Size, .Layout, .Paint, .Style}
		case "content": s.contain += {.Layout, .Paint, .Style}
		case "size": s.contain += {.Size}
		case "inline-size": s.contain += {.Inline_Size}
		case "layout": s.contain += {.Layout}
		case "paint": s.contain += {.Paint}
		case "style": s.contain += {.Style}
		}
		return true
	case .Container_Type: return set_kw(&s.container_type, t[:1])
	case .Container_Name:
		s.container_name = is_ident(t, "none") ? 0 : t[0].atom
		return true
	case .Will_Change:
		s.will_change = false
		for x in t do switch atom_string(x.atom) {
		case "transform", "opacity", "translate", "scale", "rotate", "filter", "z-index", "position", "top", "left": s.will_change = true
		}
		return true
	case .Isolation: s.isolate = is_ident(t, "isolate"); return true
	case .Clip_Path, .Clip:
		s.clip_all = false
		if t[0].kind == .Function {
			args := split_tokens(split_tokens(group_args(t, 0), ',')[0], 0)
			v := parse_calc(ctx, args[0]) or_return
			switch atom_string(t[0].atom) {
			case "inset": s.clip_all = v.len.pct >= 0.5
			case "rect": s.clip_all = true
			}
		}
		return true
	case .Scrollbar_Width: return set_kw(&s.scrollbar_width, t)
	case .Scrollbar_Gutter: return set_kw(&s.scrollbar_gutter, t[:1])
	case .Scrollbar_Color:
		s.scrollbar_color = {}
		if is_ident(t, "auto") do return true
		parts := split_tokens(t, 0)
		if len(parts) != 2 do return false
		return svg_paint(ctx, &s.scrollbar_color[0], parts[0]) && svg_paint(ctx, &s.scrollbar_color[1], parts[1])
	case .Appearance: s.appearance_none = is_ident(t, "none"); return true
	case .Table_Layout: return set_kw(&s.table_layout, t)
	case .Resize: s.resize_ = !is_ident(t, "none"); return true
	case .Transition: return parse_transitions(ctx, &s.transitions, t)
	case .Animation: return parse_animations(ctx, &s.animations, t)
	case .Transition_Property, .Transition_Duration, .Transition_Delay, .Transition_Timing_Function: return edit_transitions(ctx, p, t)
	case .Animation_Name, .Animation_Duration, .Animation_Delay, .Animation_Timing_Function, .Animation_Iteration_Count,
	     .Animation_Direction, .Animation_Fill_Mode, .Animation_Play_State: return edit_animations(ctx, p, t)

	case .Font:
		for q in shorthand_longhands(.Font) do reset(ctx, q)
		pieces := split_tokens(t, 0)
		used := 0
		sized := false
		for piece in pieces {
			if sized do break
			used += len(piece)
			if is_ident(piece, "normal") do continue
			body := piece
			lh: []Token
			for x, i in piece do if is_delim(x, '/') {
				body, lh = piece[:i], piece[i + 1:]
				break
			}
			if len(lh) == 0 && len(body) == 1 && body[0].kind == .Ident && apply_value(ctx, .Font_Style, body) do continue
			if len(body) == 1 && (body[0].kind == .Ident || body[0].unit == .None) && apply_value(ctx, .Font_Weight, body) do continue
			apply_value(ctx, .Font_Size, body) or_return
			ctx.font_size = f64(s.font_size)
			// "14px / 20px" has the slash in separate tokens.
			for used < len(t) && (is_delim(t[used], '/') || used > 0 && is_delim(t[used - 1], '/') || t[used].kind == .Number) {
				if t[used].kind == .Number do lh = t[used:used + 1]
				used += 1
			}
			if len(lh) > 0 do apply_value(ctx, .Line_Height, lh) or_return
			sized = true
		}
		return sized && apply_value(ctx, .Font_Family, t[used:])
	case .Margin: return apply4(ctx, {.Margin_Top, .Margin_Right, .Margin_Bottom, .Margin_Left}, t)
	case .Padding: return apply4(ctx, {.Padding_Top, .Padding_Right, .Padding_Bottom, .Padding_Left}, t)
	case .Inset: return apply4(ctx, {.Top, .Right, .Bottom, .Left}, t)
	case .Border_Width: return apply4(ctx, {.Border_Top_Width, .Border_Right_Width, .Border_Bottom_Width, .Border_Left_Width}, t)
	case .Border_Style: return apply4(ctx, {.Border_Top_Style, .Border_Right_Style, .Border_Bottom_Style, .Border_Left_Style}, t)
	case .Border_Color: return apply4(ctx, {.Border_Top_Color, .Border_Right_Color, .Border_Bottom_Color, .Border_Left_Color}, t)
	case .Border_Radius:
		return apply4(ctx, {.Border_Top_Left_Radius, .Border_Top_Right_Radius, .Border_Bottom_Right_Radius, .Border_Bottom_Left_Radius}, split_tokens(t, '/')[0])
	case .Border:
		for i in 0 ..< 4 do apply_line(ctx, Prop(int(Prop.Border_Top_Width) + i), Prop(int(Prop.Border_Top_Style) + i), Prop(int(Prop.Border_Top_Color) + i), t) or_return
		return true
	case .Border_Top, .Border_Right, .Border_Bottom, .Border_Left:
		i := int(p) - int(Prop.Border_Top)
		return apply_line(ctx, Prop(int(Prop.Border_Top_Width) + i), Prop(int(Prop.Border_Top_Style) + i), Prop(int(Prop.Border_Top_Color) + i), t)
	case .Border_Block: return apply_value(ctx, .Border_Top, t) && apply_value(ctx, .Border_Bottom, t)
	case .Border_Inline: return apply_value(ctx, .Border_Left, t) && apply_value(ctx, .Border_Right, t)
	case .Outline: return apply_line(ctx, .Outline_Width, .Outline_Style, .Outline_Color, t)
	case .Background: return parse_background(ctx, t)
	case .Mask: return parse_mask(ctx, t)
	case .Overflow: return apply2(ctx, .Overflow_X, .Overflow_Y, t)
	case .Flex:
		s.flex_grow, s.flex_shrink, s.flex_basis = 1, 1, px(0)
		if is_ident(t, "none") {
			s.flex_grow, s.flex_shrink, s.flex_basis = 0, 0, {}
			return true
		}
		if is_ident(t, "auto") {
			s.flex_basis = {}
			return true
		}
		n := 0
		for piece in split_tokens(t, 0) {
			if v, ok := parse_number(ctx, piece); ok && n < 2 {
				if n == 0 do s.flex_grow = f32(v)
				else do s.flex_shrink = f32(v)
				n += 1
				continue
			}
			set_len(ctx, &s.flex_basis, piece) or_return
			if n == 0 do n = 2
		}
		return true
	case .Flex_Flow:
		reset(ctx, .Flex_Direction)
		reset(ctx, .Flex_Wrap)
		for piece in split_tokens(t, 0) do if !set_kw(&s.flex_direction, piece) && !set_kw(&s.flex_wrap, piece) do return false
		return true
	case .Gap: return apply2(ctx, .Row_Gap, .Column_Gap, t)
	case .Grid_Area:
		parts := split_tokens(t, '/')
		s.grid_line = {}
		for part, i in parts do if i < 4 do set_grid_line(&s.grid_line[i], part) or_return
		if len(parts) == 1 && s.grid_line[0].kind == .Name do s.grid_line = {s.grid_line[0], s.grid_line[0], s.grid_line[0], s.grid_line[0]}
		return true
	case .Grid_Row: return set_grid_pair(&s.grid_line[0], &s.grid_line[2], t)
	case .Grid_Column: return set_grid_pair(&s.grid_line[1], &s.grid_line[3], t)
	case .Grid_Template:
		parts := split_tokens(t, '/')
		s.grid_areas = {}
		set_tracks(ctx, &s.grid_rows, parts[0]) or_return
		return len(parts) < 2 || set_tracks(ctx, &s.grid_cols, parts[1])
	case .Place_Content: return apply2(ctx, .Align_Content, .Justify_Content, t)
	case .Place_Items: return apply2(ctx, .Align_Items, .Justify_Items, t)
	case .Place_Self: return apply2(ctx, .Align_Self, .Justify_Self, t)
	case .Container:
		parts := split_tokens(t, '/')
		s.container_type = .Normal
		apply_value(ctx, .Container_Name, parts[0]) or_return
		return len(parts) < 2 || apply_value(ctx, .Container_Type, parts[1])
	case .List_Style:
		for piece in split_tokens(t, 0) do if v, ok := keyword(List_Style, piece); ok do s.list_style = v
		return true
	case .Text_Wrap:
		wrap := !is_ident(t, "nowrap")
		#partial switch s.white_space {
		case .Normal, .Nowrap: s.white_space = wrap ? .Normal : .Nowrap
		case .Pre, .Pre_Wrap: s.white_space = wrap ? .Pre_Wrap : .Pre
		}
		return true
	case .White_Space_Collapse:
		wraps := s.white_space != .Nowrap && s.white_space != .Pre
		if is_ident(t, "collapse") do s.white_space = wraps ? .Normal : .Nowrap
		else do s.white_space = wraps ? .Pre_Wrap : .Pre
		return true
	case .Margin_Block: return apply2(ctx, .Margin_Top, .Margin_Bottom, t)
	case .Margin_Inline: return apply2(ctx, .Margin_Left, .Margin_Right, t)
	case .Padding_Block: return apply2(ctx, .Padding_Top, .Padding_Bottom, t)
	case .Padding_Inline: return apply2(ctx, .Padding_Left, .Padding_Right, t)
	case .Inset_Block: return apply2(ctx, .Top, .Bottom, t)
	case .Inset_Inline: return apply2(ctx, .Left, .Right, t)
	}
	return false
}

@(private = "file")
Wide :: enum { No, Inherit, Initial, Unset }

// Applies a declaration: CSS-wide keywords, var(), then the value itself.
@(private)
apply_decl :: proc(ctx: ^Value_Ctx, d: ^Decl) {
	t := d.tokens
	invalid := false
	if d.var {
		out := make([dynamic]Token, 0, len(t) + 8, context.temp_allocator)
		if substitute_vars(ctx.s.vars, t, &out) {
			// Drop the placeholders of empty custom properties.
			n := 0
			for x in out do if x.kind != .None {
				out[n] = x
				n += 1
			}
			t = out[:n]
			if n > 0 do t[0].ws = false
		} else {
			invalid = true
		}
	}
	wide := Wide.No
	if invalid {
		wide = .Unset
	} else if len(t) == 1 && t[0].kind == .Ident {
		switch atom_string(atom_lower(t[0].atom)) {
		case "inherit": wide = .Inherit
		case "initial": wide = .Initial
		case "unset", "revert", "revert-layer": wide = .Unset
		}
	}
	if wide == .No {
		if !d.var {
			// Invalid at parse time: the declaration is ignored, but a shorthand may have been half applied.
			if len(shorthand_longhands(d.prop)) > 0 {
				saved := ctx.s^
				if !apply_value(ctx, d.prop, t) do ctx.s^ = saved
			} else do apply_value(ctx, d.prop, t)
			return
		}
		if apply_value(ctx, d.prop, t) do return
		wide = .Unset
	}
	apply_wide :: proc(ctx: ^Value_Ctx, p: Prop, wide: Wide) {
		if prop_info[p].size == 0 do return
		from := &initial_style
		if wide == .Inherit || wide == .Unset && prop_info[p].inherited do from = ctx.parent
		copy_prop(ctx.s, from, p)
	}
	if d.prop == .All {
		for p in Prop(1) ..= LAST_LONGHAND do if p != .Direction && p != .Unicode_Bidi do apply_wide(ctx, p, wide)
		return
	}
	if list := shorthand_longhands(d.prop); len(list) > 0 {
		for p in list do apply_wide(ctx, p, wide)
		return
	}
	apply_wide(ctx, d.prop, wide)
}

// Fonts, color scheme and color come first: other values depend on them.
@(private)
prop_phase :: proc(p: Prop) -> int {
	#partial switch p {
	case .Custom: return 0
	case .Color_Scheme, .Font, .Font_Size, .Font_Family, .Font_Weight, .Font_Style, .Font_Feature_Settings, .Font_Variation_Settings,
	     .Letter_Spacing, .All, .Line_Height, .Color, .Direction: return 1
	}
	return 2
}

// Parses "prop: value; ..." into declarations. The token lists live in `allocator`.
parse_declarations :: proc(css: string, allocator := context.allocator) -> []Decl {
	props_init()
	out := make([dynamic]Decl, 0, 8, allocator)
	t := css_tokenize(css)
	start := 0
	i := 0
	for i <= len(t) {
		if i == len(t) || is_delim(t[i], ';') {
			if d, ok := make_decl(t[start:i], allocator); ok do append(&out, d)
			i += 1
			start = i
			continue
		}
		i = group_end_or_next(t, i)
	}
	return out[:]
}

// `t` is "name : value [!important]".
@(private)
make_decl :: proc(tokens: []Token, allocator := context.allocator) -> (d: Decl, ok: bool) {
	t := tokens
	if len(t) < 2 || t[0].kind != .Ident || !is_delim(t[1], ':') do return
	name := atom_string(t[0].atom)
	t = t[2:]
	if len(name) > 2 && name[:2] == "--" {
		d.prop = .Custom
		d.custom = tokens[0].atom
	} else {
		d.prop = prop_from_atom(tokens[0].atom)
		if d.prop == .None || d.prop == .Ignored do return
	}
	if len(t) >= 2 && is_delim(t[len(t) - 2], '!') && t[len(t) - 1].kind == .Ident && atom_string(atom_lower(t[len(t) - 1].atom)) == "important" {
		d.important = true
		t = t[:len(t) - 2]
	}
	if len(t) == 0 && d.prop != .Custom do return
	d.tokens = slice.clone(t, allocator)
	if len(t) > 0 do d.tokens[0].ws = false
	d.var = has_var(t)
	return d, true
}

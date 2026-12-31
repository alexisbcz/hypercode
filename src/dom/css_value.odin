// CSS values: var() substitution, lengths and math functions, colors.
package dom

import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"

// Custom properties of one element; undeclared names are looked up in `parent`.
Vars :: struct {
	values: map[Atom][]Token, // owned; nil = guaranteed-invalid
	parent: ^Vars,
	refs:   i32,
}

@(private)
vars_retain :: proc(v: ^Vars) -> ^Vars {
	if v != nil do v.refs += 1
	return v
}

@(private)
vars_release :: proc(first: ^Vars) {
	v := first
	for v != nil {
		v.refs -= 1
		if v.refs > 0 do return
		up := v.parent
		for _, t in v.values do delete(t, heap())
		delete(v.values)
		free(v, heap())
		v = up
	}
}

@(private)
vars_get :: proc(first: ^Vars, name: Atom) -> ([]Token, bool) {
	for v := first; v != nil; v = v.parent do if t, ok := v.values[name]; ok do return t, t != nil
	return nil, false
}

@(private)
vars_equal :: proc(a, b: ^Vars) -> bool {
	if a == b do return true
	if a == nil || b == nil || a.parent != b.parent || len(a.values) != len(b.values) do return false
	for name, t in a.values {
		u, ok := b.values[name]
		if !ok || (t == nil) != (u == nil) || !tokens_equal(t, u) do return false
	}
	return true
}

// Everything a value may depend on while it is computed.
@(private)
Value_Ctx :: struct {
	doc:       ^Document,
	node:      ^Node,
	s:         ^Style, // being computed
	parent:    ^Style,
	font_size: f64, // basis of em
}

@(private)
has_var :: proc(t: []Token) -> bool {
	@(static) name: Atom
	if name == 0 do name = atom("var")
	for x in t do if x.kind == .Function && x.atom == name do return true
	return false
}

// Appends `t` with var() replaced. False when a reference is invalid and has no fallback.
@(private)
substitute_vars :: proc(vars: ^Vars, t: []Token, out: ^[dynamic]Token, depth := 0) -> bool {
	@(static) name: Atom
	if name == 0 do name = atom("var")
	if depth > 40 do return false
	i := 0
	for i < len(t) {
		if t[i].kind != .Function || t[i].atom != name {
			append(out, t[i])
			i += 1
			continue
		}
		args := group_args(t, i)
		first := len(out)
		if len(args) == 0 || args[0].kind != .Ident do return false
		if v, ok := vars_get(vars, args[0].atom); ok {
			append(out, ..v)
		} else {
			if len(args) < 2 || !is_delim(args[1], ',') do return false
			if !substitute_vars(vars, args[2:], out, depth + 1) do return false
		}
		if first < len(out) do out[first].ws = t[i].ws
		next := group_end(t, i)
		// Substitution does not glue tokens together.
		if next < len(t) && t[next].kind != .Close && !is_delim(t[next], ',') && len(out) > first {
			if t[next].kind == .Ident || t[next].kind == .Number || t[next].kind == .Function {
				append(out, t[next])
				out[len(out) - 1].ws = true
				if t[next].kind != .Function || t[next].atom != name {
					i = next + 1
					continue
				}
				pop(out)
			}
		}
		i = next
	}
	return true
}

// Builds the Vars of an element from its custom declarations in cascade order (later wins).
@(private)
vars_create :: proc(parent: ^Vars, decls: []^Decl) -> ^Vars {
	raw := make(map[Atom][]Token, len(decls) * 2, context.temp_allocator)
	for d in decls do raw[d.custom] = d.tokens
	v := new(Vars, heap())
	v.refs = 1
	v.parent = vars_retain(parent)
	v.values = make(map[Atom][]Token, len(raw) * 2, heap())
	busy := make([dynamic]Atom, 0, 8, context.temp_allocator)
	resolve :: proc(v: ^Vars, raw: map[Atom][]Token, busy: ^[dynamic]Atom, name: Atom) {
		if name in v.values do return
		t := raw[name]
		if len(t) == 1 && t[0].kind == .Ident {
			switch atom_string(t[0].atom) {
			case "initial":
				v.values[name] = nil
				return
			case "inherit", "unset", "revert", "revert-layer":
				up, ok := vars_get(v.parent, name)
				v.values[name] = ok ? slice.clone(up, heap()) : nil
				return
			}
		}
		if !has_var(t) {
			v.values[name] = len(t) > 0 ? slice.clone(t, heap()) : make([]Token, 0, heap())
			if len(t) == 0 do v.values[name] = slice.clone([]Token{{}}, heap()) // empty but valid
			return
		}
		append(busy, name)
		for x, i in t do if x.kind == .Function && atom_string(x.atom) == "var" && i + 1 < len(t) {
			ref := t[i + 1].atom
			if slice.contains(busy[:], ref) {
				v.values[name] = nil
				pop(busy)
				return
			}
			if ref in raw do resolve(v, raw, busy, ref)
		}
		pop(busy)
		if name in v.values do return // invalidated through a cycle
		out := make([dynamic]Token, 0, len(t) + 8, context.temp_allocator)
		if substitute_vars(v, t, &out) {
			v.values[name] = slice.clone(len(out) > 0 ? out[:] : []Token{{}}, heap())
		} else {
			v.values[name] = nil
		}
	}
	for d in decls do resolve(v, raw, &busy, d.custom)
	return v
}

// ---- lengths ----

len_resolve :: proc(l: Length, basis: f64) -> f64 {
	#partial switch l.kind {
	case .Fixed: return l.pct == 0 ? l.px : l.px + f64(l.pct) * basis // the basis may be NaN: an indefinite height
	case .Expr:
		c := l.expr
		switch c.op {
		case .Leaf: return len_resolve(c.args[0], basis)
		case .Add:
			sum := 0.0
			for a in c.args do sum += len_resolve(a, basis)
			return sum
		case .Mul: return len_resolve(c.args[0], basis) * c.k
		case .Min:
			v := len_resolve(c.args[0], basis)
			for a in c.args[1:] do v = min(v, len_resolve(a, basis))
			return v
		case .Max:
			v := len_resolve(c.args[0], basis)
			for a in c.args[1:] do v = max(v, len_resolve(a, basis))
			return v
		case .Clamp:
			return max(len_resolve(c.args[0], basis), min(len_resolve(c.args[1], basis), len_resolve(c.args[2], basis)))
		case .Round:
			step := len_resolve(c.args[1], basis)
			return step == 0 ? 0 : math.round(len_resolve(c.args[0], basis) / step) * step
		}
	}
	return 0
}

@(private)
len_has_pct :: proc(l: Length) -> bool {
	return l.kind == .Fixed && l.pct != 0 || l.kind == .Expr
}

// A length usable without content measurement.
@(private)
len_definite :: proc(l: Length) -> bool {return l.kind == .Fixed || l.kind == .Expr}

@(private = "file")
expr :: proc(op: Calc_Op, args: []Length, k := 0.0) -> Length {
	c: Calc
	mem.zero_item(&c)
	c.op = op
	c.args = intern_list(args)
	c.k = k
	return {expr = intern_one(c), kind = .Expr}
}

// Result of a math expression. Plain numbers, angles (radians) and times (ms) set `number`.
@(private)
Calc_Value :: struct { len: Length, number: bool }

@(private)
num_value :: proc(v: f64) -> Calc_Value {return {{px = v, kind = .Fixed}, true}}

@(private)
unit_value :: proc(ctx: ^Value_Ctx, v: f64, u: Unit) -> (r: Calc_Value, ok: bool) {
	l := px(v)
	switch u {
	case .None, .Fr, .X: return num_value(v), true
	case .Percent: return {pct(v), false}, true
	case .Px:
	case .Em: l.px = v * ctx.font_size
	case .Rem: l.px = v * f64(ctx.doc.root_font_size)
	case .Ch: l.px = v * font_ch(ctx.doc, ctx.s, ctx.font_size)
	case .Ex: l.px = v * font_ex(ctx.doc, ctx.s, ctx.font_size)
	case .Lh: l.px = v * line_height_px(ctx.doc, ctx.s)
	case .Vw, .Vh, .Vmin, .Vmax:
		ctx.s.uses_viewport = true
		w, h := ctx.doc.width, ctx.doc.height
		#partial switch u {
		case .Vw: l.px = v * w / 100
		case .Vh: l.px = v * h / 100
		case .Vmin: l.px = v * min(w, h) / 100
		case .Vmax: l.px = v * max(w, h) / 100
		}
	case .Cqw, .Cqi:
		ctx.s.uses_container = true
		l.px = v * container_basis(ctx.doc, ctx.node, false) / 100
	case .Cqh, .Cqb:
		ctx.s.uses_container = true
		l.px = v * container_basis(ctx.doc, ctx.node, true) / 100
	case .Pt: l.px = v * 96 / 72
	case .Pc: l.px = v * 16
	case .In: l.px = v * 96
	case .Cm: l.px = v * 96 / 2.54
	case .Mm: l.px = v * 96 / 25.4
	case .S: return num_value(v * 1000), true
	case .Ms: return num_value(v), true
	case .Deg: return num_value(math.to_radians(v)), true
	case .Rad: return num_value(v), true
	case .Grad: return num_value(v * math.PI / 200), true
	case .Turn: return num_value(v * 2 * math.PI), true
	case .Unknown: return {}, false
	}
	return {l, false}, true
}

@(private = "file")
calc_scale :: proc(a: Calc_Value, k: f64) -> Calc_Value {
	if a.len.kind == .Fixed do return {{px = a.len.px * k, pct = a.len.pct * f32(k), kind = .Fixed}, a.number}
	return {expr(.Mul, []Length{a.len}, k), false}
}

@(private = "file")
calc_add :: proc(a, b: Calc_Value) -> Calc_Value {
	if a.len.kind == .Fixed && b.len.kind == .Fixed {
		return {{px = a.len.px + b.len.px, pct = a.len.pct + b.len.pct, kind = .Fixed}, a.number && b.number}
	}
	return {expr(.Add, []Length{a.len, b.len}), false}
}

@(private = "file")
calc_sum :: proc(ctx: ^Value_Ctx, t: []Token) -> (r: Calc_Value, ok: bool) {
	start := 0
	sign := 1.0
	have := false
	i := 0
	for i <= len(t) {
		at_end := i == len(t)
		if at_end || t[i].kind == .Delim && (t[i].ch == '+' || t[i].ch == '-') && i > start {
			v := calc_product(ctx, t[start:i]) or_return
			v = calc_scale(v, sign)
			r = have ? calc_add(r, v) : v
			have = true
			if at_end do break
			sign = t[i].ch == '-' ? -1 : 1
			start = i + 1
			i += 1
			continue
		}
		i = t[i].kind == .Function || t[i].kind == .Open ? group_end(t, i) : i + 1
	}
	return r, have
}

@(private = "file")
calc_product :: proc(ctx: ^Value_Ctx, t: []Token) -> (r: Calc_Value, ok: bool) {
	i := 0
	op: u8 = 0
	have := false
	for i < len(t) {
		if t[i].kind == .Delim && (t[i].ch == '*' || t[i].ch == '/') {
			op = t[i].ch
			i += 1
			continue
		}
		v: Calc_Value
		neg := false
		if t[i].kind == .Delim && (t[i].ch == '-' || t[i].ch == '+') {
			neg = t[i].ch == '-'
			i += 1
			if i >= len(t) do return
		}
		#partial switch t[i].kind {
		case .Number:
			v = unit_value(ctx, t[i].num, t[i].unit) or_return
			i += 1
		case .Open, .Function:
			v = calc_group(ctx, t[i:]) or_return
			i = group_end(t, i)
		case .Ident:
			switch atom_string(t[i].atom) {
			case "infinity": v = num_value(math.INF_F64)
			case "pi": v = num_value(math.PI)
			case "e": v = num_value(math.E)
			case: return
			}
			i += 1
		case: return
		}
		if neg do v = calc_scale(v, -1)
		switch op {
		case 0:
			if have do return {}, false
			r = v
		case '*':
			if v.number do r = calc_scale(r, v.len.px)
			else if r.number do r = calc_scale(v, r.len.px)
			else do return {}, false
		case '/':
			if v.len.kind != .Fixed || v.len.px == 0 do return {}, false
			if v.number do r = calc_scale(r, 1 / v.len.px)
			else if v.len.pct == 0 && r.len.kind == .Fixed && r.len.pct == 0 do r = num_value(r.len.px / v.len.px)
			else do return {}, false
		}
		have = true
		op = 0
	}
	return r, have
}

// `t` starts at a math function or a parenthesis.
@(private = "file")
calc_group :: proc(ctx: ^Value_Ctx, t: []Token) -> (r: Calc_Value, ok: bool) {
	args := group_args(t, 0)
	if t[0].kind == .Open do return calc_sum(ctx, args)
	name := atom_string(atom_lower(t[0].atom))
	switch name {
	case "calc", "-webkit-calc": return calc_sum(ctx, args)
	case "min", "max", "clamp", "round", "abs", "sign", "mod":
		parts := split_tokens(args, ',')
		vals := make([dynamic]Calc_Value, 0, 4, context.temp_allocator)
		plain, number := true, true
		for part in parts {
			if name == "round" && len(part) == 1 && part[0].kind == .Ident do continue // strategy; `nearest` is what upstream uses
			v := calc_sum(ctx, part) or_return
			if len_has_pct(v.len) do plain = false
			if !v.number do number = false
			append(&vals, v)
		}
		if len(vals) == 0 do return
		if name == "round" && len(vals) == 1 do append(&vals, Calc_Value{px(1), number})
		if name == "clamp" && len(vals) != 3 do return
		if plain {
			v := vals[0].len.px
			switch name {
			case "min": for x in vals do v = min(v, x.len.px)
			case "max": for x in vals do v = max(v, x.len.px)
			case "clamp": v = max(vals[0].len.px, min(vals[1].len.px, vals[2].len.px))
			case "round": v = vals[1].len.px == 0 ? 0 : math.round(v / vals[1].len.px) * vals[1].len.px
			case "abs": v = abs(v)
			case "sign": v = v > 0 ? 1 : v < 0 ? -1 : 0
			case "mod": if len(vals) > 1 && vals[1].len.px != 0 do v -= math.floor(v / vals[1].len.px) * vals[1].len.px
			}
			return {px(v), number}, true
		}
		ls := make([]Length, len(vals), context.temp_allocator)
		for x, i in vals do ls[i] = x.len
		op: Calc_Op
		switch name {
		case "min": op = .Min
		case "max": op = .Max
		case "clamp": op = .Clamp
		case "round": op = .Round
		case: return
		}
		return {expr(op, ls), false}, true
	}
	return
}

// Any numeric token or math function.
@(private)
parse_calc :: proc(ctx: ^Value_Ctx, t: []Token) -> (r: Calc_Value, ok: bool) {
	if len(t) == 0 do return
	if len(t) == 1 {
		if t[0].kind != .Number do return
		return unit_value(ctx, t[0].num, t[0].unit)
	}
	if t[0].kind != .Function || group_end(t, 0) != len(t) do return
	return calc_group(ctx, t)
}

// Length or percentage; a unitless number is accepted when zero.
@(private)
parse_length :: proc(ctx: ^Value_Ctx, t: []Token) -> (l: Length, ok: bool) {
	v := parse_calc(ctx, t) or_return
	if v.number && v.len.px != 0 do return {}, false
	return v.len, true
}

@(private)
parse_number :: proc(ctx: ^Value_Ctx, t: []Token) -> (v: f64, ok: bool) {
	c := parse_calc(ctx, t) or_return
	return c.len.px, c.number
}

// Number or percentage as a fraction.
@(private)
parse_fraction :: proc(ctx: ^Value_Ctx, t: []Token) -> (v: f64, ok: bool) {
	c := parse_calc(ctx, t) or_return
	if c.number do return c.len.px, true
	return f64(c.len.pct), c.len.kind == .Fixed && c.len.px == 0
}

// ---- colors ----

@(private = "file")
named_colors: map[string]u32

@(private = "file")
rgb8 :: proc(v: u32, a: f32 = 1) -> Color {
	return {f32(v >> 16 & 255) / 255, f32(v >> 8 & 255) / 255, f32(v & 255) / 255, a}
}

@(private = "file")
parse_hex :: proc(s: string) -> (c: Color, ok: bool) {
	d: [8]f32
	if len(s) != 3 && len(s) != 4 && len(s) != 6 && len(s) != 8 do return
	for i in 0 ..< len(s) {
		ch := s[i]
		switch {
		case ch >= '0' && ch <= '9': d[i] = f32(ch - '0')
		case ch >= 'a' && ch <= 'f': d[i] = f32(ch - 'a' + 10)
		case ch >= 'A' && ch <= 'F': d[i] = f32(ch - 'A' + 10)
		case: return
		}
	}
	c = {0, 0, 0, 1}
	if len(s) <= 4 {
		for i in 0 ..< len(s) do c[i] = d[i] * 17 / 255
	} else {
		for i in 0 ..< len(s) / 2 do c[i] = (d[i * 2] * 16 + d[i * 2 + 1]) / 255
	}
	return c, true
}

@(private = "file")
to_linear :: proc(v: f64) -> f64 {
	a := abs(v)
	return a <= 0.04045 ? v / 12.92 : math.copy_sign(math.pow((a + 0.055) / 1.055, 2.4), v)
}
@(private = "file")
to_gamma :: proc(v: f64) -> f64 {
	a := abs(v)
	return a <= 0.0031308 ? v * 12.92 : math.copy_sign(1.055 * math.pow(a, 1 / 2.4) - 0.055, v)
}

@(private = "file")
Color_Space :: enum { Srgb, Srgb_Linear, Lab, Lch, Oklab, Oklch, Hsl }

@(private = "file")
to_space :: proc(c: Color, sp: Color_Space) -> [3]f64 {
	r, g, b := f64(c.r), f64(c.g), f64(c.b)
	switch sp {
	case .Srgb: return {r, g, b}
	case .Hsl:
		hi, lo := max(r, g, b), min(r, g, b)
		l, d := (hi + lo) / 2, hi - lo
		if d == 0 do return {0, 0, l}
		sat := d / (1 - abs(2 * l - 1))
		h: f64
		switch hi {
		case r: h = (g - b) / d
		case g: h = (b - r) / d + 2
		case: h = (r - g) / d + 4
		}
		return {h * 60 < 0 ? h * 60 + 360 : h * 60, sat, l}
	case .Srgb_Linear, .Lab, .Lch, .Oklab, .Oklch:
	}
	r, g, b = to_linear(r), to_linear(g), to_linear(b)
	v: [3]f64
	#partial switch sp {
	case .Srgb_Linear: return {r, g, b}
	case .Lab, .Lch:
		// Linear sRGB to XYZ D50 (Bradford-adapted).
		x := 0.4360747 * r + 0.3850649 * g + 0.1430804 * b
		y := 0.2225045 * r + 0.7168786 * g + 0.0606169 * b
		z := 0.0139322 * r + 0.0971045 * g + 0.7141733 * b
		f :: proc(t: f64) -> f64 {return t > 216.0 / 24389 ? math.cbrt(t) : (24389.0 / 27 * t + 16) / 116}
		fx, fy, fz := f(x / 0.9642956), f(y), f(z / 0.8251046)
		v = {116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz)}
	case:
		l := math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
		m := math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
		n := math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
		v = {
			0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * n,
			1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * n,
			0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * n,
		}
	}
	if sp == .Lch || sp == .Oklch {
		h := math.to_degrees(math.atan2(v.z, v.y))
		return {v.x, math.hypot(v.y, v.z), h < 0 ? h + 360 : h}
	}
	return v
}

@(private = "file")
from_space :: proc(in_: [3]f64, a: f64, sp: Color_Space) -> Color {
	v := in_
	switch sp {
	case .Srgb: return {f32(v.x), f32(v.y), f32(v.z), f32(a)}
	case .Hsl:
		h := math.mod(math.mod(v.x, 360) + 360, 360)
		c := (1 - abs(2 * v.z - 1)) * v.y
		x := c * (1 - abs(math.mod(h / 60, 2) - 1))
		m := v.z - c / 2
		o: [3]f64
		switch int(h / 60) {
		case 0: o = {c, x, 0}
		case 1: o = {x, c, 0}
		case 2: o = {0, c, x}
		case 3: o = {0, x, c}
		case 4: o = {x, 0, c}
		case: o = {c, 0, x}
		}
		return {f32(o.x + m), f32(o.y + m), f32(o.z + m), f32(a)}
	case .Lch, .Oklch:
		h := math.to_radians(v.z)
		v = {v.x, v.y * math.cos(h), v.y * math.sin(h)}
	case .Srgb_Linear, .Lab, .Oklab:
	}
	r, g, b: f64
	#partial switch sp {
	case .Srgb_Linear: r, g, b = v.x, v.y, v.z
	case .Lab, .Lch:
		fy := (v.x + 16) / 116
		fx, fz := fy + v.y / 500, fy - v.z / 200
		inv :: proc(t: f64) -> f64 {return t * t * t > 216.0 / 24389 ? t * t * t : (116 * t - 16) * 27 / 24389}
		x := inv(fx) * 0.9642956
		y := v.x > 8 ? fy * fy * fy : v.x * 27 / 24389
		z := inv(fz) * 0.8251046
		r = 3.1338561 * x - 1.6168667 * y - 0.4906146 * z
		g = -0.9787684 * x + 1.9161415 * y + 0.0334540 * z
		b = 0.0719453 * x - 0.2289914 * y + 1.4052427 * z
	case:
		l := v.x + 0.3963377774 * v.y + 0.2158037573 * v.z
		m := v.x - 0.1055613458 * v.y - 0.0638541728 * v.z
		n := v.x - 0.0894841775 * v.y - 1.2914855480 * v.z
		l, m, n = l * l * l, m * m * m, n * n * n
		r = 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * n
		g = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * n
		b = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * n
	}
	return {f32(clamp(to_gamma(r), 0, 1)), f32(clamp(to_gamma(g), 0, 1)), f32(clamp(to_gamma(b), 0, 1)), f32(a)}
}

@(private = "file")
space_from_name :: proc(s: string) -> (Color_Space, bool) {
	switch s {
	case "srgb": return .Srgb, true
	case "srgb-linear": return .Srgb_Linear, true
	case "lab": return .Lab, true
	case "lch": return .Lch, true
	case "oklab": return .Oklab, true
	case "oklch": return .Oklch, true
	case "hsl": return .Hsl, true
	}
	return .Srgb, false
}

@(private = "file")
hue_index :: proc(sp: Color_Space) -> int {
	#partial switch sp {
	case .Lch, .Oklch: return 2
	case .Hsl: return 0
	}
	return -1
}

// Premultiplied mix in `sp`; pa + pb == 1.
@(private = "file")
mix_in_space :: proc(ca, cb: Color, pa, pb: f64, sp: Color_Space) -> Color {
	a, b := to_space(ca, sp), to_space(cb, sp)
	alpha := f64(ca.a) * pa + f64(cb.a) * pb
	if alpha <= 0 do return {}
	hue := hue_index(sp)
	// Achromatic and transparent colors take the hue of the other one.
	if hue >= 0 {
		chroma :: 1
		if ca.a == 0 || a[chroma] < 1e-4 do a[hue] = b[hue]
		if cb.a == 0 || b[chroma] < 1e-4 do b[hue] = a[hue]
		d := b[hue] - a[hue]
		if d > 180 do a[hue] += 360
		else if d < -180 do b[hue] += 360
	}
	r: [3]f64
	for i in 0 ..< 3 {
		if i == hue do r[i] = a[i] * pa + b[i] * pb
		else do r[i] = (a[i] * f64(ca.a) * pa + b[i] * f64(cb.a) * pb) / alpha
	}
	return from_space(r, alpha, sp)
}

// Interpolates premultiplied sRGB; used by transitions and gradients.
color_lerp :: proc(a, b: Color, t: f32) -> Color {
	al := a.a + (b.a - a.a) * t
	if al <= 0 do return {}
	r := (a * a.a) * (1 - t) + (b * b.a) * t
	return {r.r / al, r.g / al, r.b / al, al}
}

@(private)
parse_color :: proc(ctx: ^Value_Ctx, t: []Token) -> (c: Color, ok: bool) {
	if len(t) == 0 do return
	if len(t) == 1 {
		#partial switch t[0].kind {
		case .Hash: return parse_hex(atom_string(t[0].atom))
		case .Ident:
			name := atom_string(atom_lower(t[0].atom))
			switch name {
			case "transparent": return {}, true
			case "currentcolor": return ctx.s.color, true
			case "-webkit-focus-ring-color", "highlight", "accentcolor": return rgb8(0x005fcc), true
			case "canvastext", "windowtext", "buttontext", "fieldtext": return scheme_is_dark(ctx.doc, ctx.s) ? rgb8(0xffffff) : rgb8(0), true
			case "canvas", "window", "field": return scheme_is_dark(ctx.doc, ctx.s) ? rgb8(0x121212) : rgb8(0xffffff), true
			case "graytext": return rgb8(0x808080), true
			}
			if named_colors == nil {
				named_colors = make(map[string]u32, 512, heap())
				for n in NAMED_COLORS do named_colors[n.name] = n.rgb
			}
			v, found := named_colors[name]
			return rgb8(v), found
		}
		return
	}
	if t[0].kind != .Function || group_end(t, 0) != len(t) do return
	args := group_args(t, 0)
	name := atom_string(atom_lower(t[0].atom))
	switch name {
	case "light-dark":
		parts := split_tokens(args, ',')
		if len(parts) != 2 do return
		return parse_color(ctx, parts[scheme_is_dark(ctx.doc, ctx.s) ? 1 : 0])
	case "color-mix":
		parts := split_tokens(args, ',')
		if len(parts) != 3 || len(parts[0]) < 2 do return
		sp, known := space_from_name(atom_string(parts[0][1].atom))
		if !known do return
		cs: [2]Color
		ps := [2]f64{-1, -1}
		for part, i in parts[1:] {
			for piece in split_tokens(part, 0) {
				if v, vok := parse_calc(ctx, piece); vok && !v.number {
					ps[i] = f64(v.len.pct)
				} else {
					cs[i] = parse_color(ctx, piece) or_return
				}
			}
		}
		switch {
		case ps[0] < 0 && ps[1] < 0: ps = {0.5, 0.5}
		case ps[0] < 0: ps[0] = 1 - ps[1]
		case ps[1] < 0: ps[1] = 1 - ps[0]
		}
		sum := ps[0] + ps[1]
		if sum <= 0 do return
		c = mix_in_space(cs[0], cs[1], ps[0] / sum, ps[1] / sum, sp)
		if sum < 1 do c.a *= f32(sum)
		return c, true
	case "contrast-color":
		b := parse_color(ctx, args) or_return
		lin := to_space(b, .Srgb_Linear)
		y := 0.2126 * lin.x + 0.7152 * lin.y + 0.0722 * lin.z
		return (y + 0.05) * (y + 0.05) > 0.05 * 1.05 ? rgb8(0) : rgb8(0xffffff), true
	}
	sp: Color_Space
	rest := args
	switch name {
	case "rgb", "rgba": sp = .Srgb
	case "hsl", "hsla": sp = .Hsl
	case "lab": sp = .Lab
	case "lch": sp = .Lch
	case "oklab": sp = .Oklab
	case "oklch": sp = .Oklch
	case "color": sp = .Srgb
	case: return
	}
	base: [3]f64
	base_a := 1.0
	relative := false
	if len(rest) > 1 && is_ident(rest[:1], "from") {
		pieces := split_tokens(rest[1:], 0)
		if len(pieces) < 2 do return
		bc := parse_color(ctx, pieces[0]) or_return
		base = to_space(bc, sp)
		base_a = f64(bc.a)
		relative = true
		rest = rest[1 + len(pieces[0]):]
	}
	if name == "color" {
		if len(rest) == 0 do return
		known: bool
		sp, known = space_from_name(atom_string(rest[0].atom))
		if !known do return
		rest = rest[1:]
	}
	comp := make([dynamic][]Token, 0, 4, context.temp_allocator)
	for by_comma in split_tokens(rest, ',') do for by_slash in split_tokens(by_comma, '/') {
		for piece in split_tokens(by_slash, 0) do append(&comp, piece)
	}
	if len(comp) < 3 do return
	v: [4]f64
	v[3] = base_a
	for part, i in comp {
		if i > 3 do break
		if len(part) == 1 && part[0].kind == .Ident {
			n := atom_string(part[0].atom)
			if n == "none" {v[i] = 0; continue}
			if !relative do return
			switch n {
			case "alpha": v[i] = base_a
			case "r": v[i] = base.x
			case "g": v[i] = base.y
			case "h": v[i] = sp == .Hsl ? base.x : base.z
			case "s": v[i] = base.y
			case "c": v[i] = base.y
			case "a": v[i] = base.y
			case "l": v[i] = sp == .Hsl ? base.z : base.x
			case "b": v[i] = base.z
			case: return
			}
			continue
		}
		cv := parse_calc(ctx, part) or_return
		x := cv.number ? cv.len.px : f64(cv.len.pct)
		if i == 3 {v[3] = clamp(x, 0, 1); continue}
		#partial switch sp {
		case .Srgb: v[i] = cv.number && name != "color" ? clamp(x / 255, 0, 1) : clamp(x, 0, 1)
		case .Hsl:
			if i == 0 do v[i] = part[0].unit != .None && part[0].unit != .Deg ? math.to_degrees(x) : cv.number && part[0].unit == .Deg ? math.to_degrees(x) : x
			else do v[i] = clamp(cv.number ? x / 100 : x, 0, 1)
		case .Lab, .Lch: v[i] = cv.number ? (part[0].unit == .Deg ? math.to_degrees(x) : x) : x * (i == 0 ? 100 : sp == .Lab ? 125 : 150)
		case .Oklab, .Oklch: v[i] = cv.number ? (part[0].unit == .Deg ? math.to_degrees(x) : x) : x * (i == 0 ? 1 : 0.4)
		case: v[i] = x
		}
	}
	return from_space({v[0], v[1], v[2]}, v[3], sp), true
}

// Parses a CSS color outside of a style context (currentColor is black, light-dark() takes the light value).
color_parse :: proc(s: string) -> (c: Color, ok: bool) {
	props_init()
	st := initial_style
	ctx := Value_Ctx{s = &st, parent = &st, font_size = 16}
	return parse_color(&ctx, css_tokenize(strings.trim_space(s)))
}

// CSS text of a color: `rgb(r, g, b)` or `rgba(r, g, b, a)`, as getComputedStyle reports it.
color_to_string :: proc(c: Color, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, c.a < 1 ? "rgba(" : "rgb(")
	for i in 0 ..< 3 {
		if i > 0 do strings.write_string(&b, ", ")
		strings.write_int(&b, int(math.round(c[i] * 255)))
	}
	if c.a < 1 {
		strings.write_string(&b, ", ")
		write_number(&b, math.round(f64(c.a) * 1000) / 1000)
	}
	strings.write_byte(&b, ')')
	return strings.to_string(b)
}

// Parses a comma or white-space separated list of plain lengths, for APIs like rootMargin.
@(private)
parse_px_list :: proc(s: string, allocator := context.temp_allocator) -> []Length {
	out := make([dynamic]Length, 0, 4, allocator)
	for t in css_tokenize(s) do if t.kind == .Number {
		append(&out, t.unit == .Percent ? pct(t.num) : px(t.num))
	}
	return out[:]
}

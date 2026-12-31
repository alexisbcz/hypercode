// CSS transitions, @keyframes animations and element.animate().
package dom

import "core:math"
import "core:slice"
import "hc:base"

Animation_Kind :: enum u8 { Transition, Css, Script }

@(private = "file")
Phase_Of :: enum u8 { Pending, Before, Active, After }

@(private = "file")
Frame_Style :: struct { offset: f64, easing: Easing, props: []Prop, style: ^Style }

@(private)
Animation :: struct {
	id:        u64,
	node:      ^Node, // nil once detached
	kind:      Animation_Kind,
	prop:      Prop, // Transition
	from, to:  ^Style, // Transition, retained
	reversed:  f64, // share of the full change that a reversed transition covers
	spec:      Anim_Spec,
	start:     f64, // on Document.animation_time; NaN until the first frame
	held:      f64, // local time while paused; NaN = running
	phase:     Phase_Of,
	iteration: f64,
	base_id:   u64, // style the frames were computed for
	frames:    []Frame_Style,
	own:       []Keyframe, // Script, owned
	on_finish: base.Listener(Animation_Outcome),
	seen:      bool,
	dead:      bool,
}

Animation_Outcome :: enum u8 { Finished, Cancelled }

// Refers to an animation without keeping it alive; every procedure ignores finished ones.
Animation_Handle :: struct { doc: ^Document, id: u64 }

// One frame of element.animate(): `css` holds declarations, "opacity: 0; transform: translateX(4px)".
Animate_Frame :: struct { offset: f64, css: string, easing: string }

Animate_Options :: struct {
	duration:   f64, // ms
	delay:      f64,
	iterations: f64, // 0 = 1; math.INF_F64 = forever
	easing:     string, // "" = linear
	fill:       Fill_Mode,
	direction:  Anim_Direction,
}

// ---- interpolation ----

@(private = "file")
bezier :: proc(p: [4]f64, x: f64) -> f64 {
	at :: proc(a, b, t: f64) -> f64 {
		u := 1 - t
		return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t
	}
	if x <= 0 do return 0
	if x >= 1 do return 1
	t := x
	for _ in 0 ..< 8 {
		e := at(p[0], p[2], t) - x
		if abs(e) < 1e-6 do return at(p[1], p[3], t)
		u := 1 - t
		slope := 3 * u * u * p[0] + 6 * u * t * (p[2] - p[0]) + 3 * t * t * (1 - p[2])
		if abs(slope) < 1e-6 do break
		t -= e / slope
	}
	lo, hi := 0.0, 1.0
	t = clamp(t, 0, 1)
	for _ in 0 ..< 32 {
		if at(p[0], p[2], t) < x do lo = t
		else do hi = t
		t = (lo + hi) / 2
	}
	return at(p[1], p[3], t)
}

@(private)
ease :: proc(e: Easing, t: f64) -> f64 {
	switch e.kind {
	case .Linear: return t
	case .Bezier: return bezier(e.p, t)
	case .Steps:
		n := f64(max(e.steps, 1))
		k := math.floor(t * n)
		jumps := n
		switch e.pos {
		case .End:
		case .Start: k += 1
		case .None: jumps = max(n - 1, 1)
		case .Both:
			k += 1
			jumps = n + 1
		}
		return clamp(k / jumps, 0, 1)
	}
	return t
}

@(private = "file")
mix32 :: proc(a, b: f32, t: f64) -> f32 {return f32(f64(a) + (f64(b) - f64(a)) * t)}

@(private = "file")
mix_color :: proc(a, b: Color, t: f64) -> Color {
	alpha := clamp(mix32(a.a, b.a, t), 0, 1)
	if alpha <= 0 do return {}
	ch :: proc(x, xa, y, ya: f32, t: f64, alpha: f32) -> f32 {return clamp(mix32(x * xa, y * ya, t) / alpha, 0, 1)}
	return {ch(a.r, a.a, b.r, b.a, t, alpha), ch(a.g, a.a, b.g, b.a, t, alpha), ch(a.b, a.a, b.b, b.a, t, alpha), alpha}
}

@(private = "file")
mix_length :: proc(a, b: Length, t: f64) -> Length {
	if a.kind != .Fixed || b.kind != .Fixed do return t < 0.5 ? a : b
	return {kind = .Fixed, px = a.px + (b.px - a.px) * t, pct = mix32(a.pct, b.pct, t)}
}

@(private = "file")
mix_transform :: proc(x, y: Transform, t: f64) -> Transform {
	identity :: proc(like: Transform) -> (r: Transform) {
		r.n = like.n
		for i in 0 ..< int(like.n) {
			r.ops[i].kind = like.ops[i].kind
			#partial switch like.ops[i].kind {
			case .Scale: r.ops[i].v = {1, 1, 0, 0, 0, 0}
			case .Matrix: r.ops[i].v = {1, 0, 0, 1, 0, 0}
			}
		}
		return
	}
	a, b := x, y
	if a.n == 0 do a = identity(b)
	if b.n == 0 do b = identity(a)
	same := a.n == b.n
	if same do for i in 0 ..< int(a.n) do if a.ops[i].kind != b.ops[i].kind do same = false
	if !same do return t < 0.5 ? x : y
	r := a
	for i in 0 ..< int(a.n) {
		for k in 0 ..< 6 do r.ops[i].v[k] = mix32(a.ops[i].v[k], b.ops[i].v[k], t)
		for k in 0 ..< 2 do r.ops[i].pct[k] = mix32(a.ops[i].pct[k], b.ops[i].pct[k], t)
	}
	return r
}

@(private = "file")
can_mix :: proc(p: Prop, a, b: ^Style) -> bool {
	if p == .Visibility do return true
	pa, pb := prop_ptr(a, p), prop_ptr(b, p)
	switch prop_info[p].interp {
	case .Discrete: return false
	case .F32, .Color, .Color_Lazy, .Length2, .Transform, .Vec2: return true
	case .Length: return (^Length)(pa).kind == .Fixed && (^Length)(pb).kind == .Fixed
	case .Svg_Paint: return (^Svg_Paint)(pa).kind == .Color && (^Svg_Paint)(pb).kind == .Color
	case .Line_Height: return (^Line_Height)(pa).kind == (^Line_Height)(pb).kind && (^Line_Height)(pa).kind != .Normal
	}
	return false
}

// dst.p = mix(a.p, b.p, t)
@(private = "file")
mix_prop :: proc(dst, a, b: ^Style, p: Prop, t: f64) {
	if p == .Visibility {
		// Visible for the whole time when either end is.
		if t <= 0 do dst.visibility = a.visibility
		else if t >= 1 do dst.visibility = b.visibility
		else do dst.visibility = a.visibility == .Visible || b.visibility == .Visible ? .Visible : t < 0.5 ? a.visibility : b.visibility
		return
	}
	if !can_mix(p, a, b) {
		copy_prop(dst, t < 0.5 ? a : b, p)
		return
	}
	copy_prop(dst, b, p) // also takes over the flags
	d, x, y := prop_ptr(dst, p), prop_ptr(a, p), prop_ptr(b, p)
	#partial switch prop_info[p].interp {
	case .F32:
		v := mix32((^f32)(x)^, (^f32)(y)^, t)
		#partial switch p {
		case .Opacity, .Fill_Opacity, .Stroke_Opacity: v = clamp(v, 0, 1)
		case .Letter_Spacing, .Word_Spacing, .Outline_Offset, .Rotate:
		case: v = max(v, 0)
		}
		(^f32)(d)^ = v
	case .Color, .Color_Lazy:
		(^Color)(d)^ = mix_color((^Color)(x)^, (^Color)(y)^, t)
		#partial switch p {
		case .Border_Top_Color: dst.color_set += {.Border_Top}
		case .Border_Right_Color: dst.color_set += {.Border_Right}
		case .Border_Bottom_Color: dst.color_set += {.Border_Bottom}
		case .Border_Left_Color: dst.color_set += {.Border_Left}
		case .Outline_Color: dst.color_set += {.Outline}
		}
	case .Length: (^Length)(d)^ = mix_length((^Length)(x)^, (^Length)(y)^, t)
	case .Length2: for i in 0 ..< 2 do (^[2]Length)(d)[i] = mix_length((^[2]Length)(x)[i], (^[2]Length)(y)[i], t)
	case .Transform: (^Transform)(d)^ = mix_transform((^Transform)(x)^, (^Transform)(y)^, t)
	case .Svg_Paint: (^Svg_Paint)(d).color = mix_color((^Svg_Paint)(x).color, (^Svg_Paint)(y).color, t)
	case .Line_Height: (^Line_Height)(d).value = (^Line_Height)(x).value + ((^Line_Height)(y).value - (^Line_Height)(x).value) * t
	case .Vec2: for i in 0 ..< 2 do (^[2]f32)(d)[i] = mix32((^[2]f32)(x)[i], (^[2]f32)(y)[i], t)
	}
}

// ---- timing ----

@(private = "file")
local_time :: proc(d: ^Document, a: ^Animation) -> f64 {
	if !is_nan(a.held) do return a.held
	return is_nan(a.start) ? 0 : d.animation_time - a.start
}

// Progress of the current iteration before easing; ok = the animation has an effect now.
@(private = "file")
progress :: proc(d: ^Document, a: ^Animation) -> (t: f64, phase: Phase_Of, iteration: f64, ok: bool) {
	spec := &a.spec
	at := local_time(d, a) - spec.delay
	total := spec.duration * spec.iterations
	if spec.duration <= 0 do total = 0
	overall: f64
	switch {
	case at < 0:
		phase = .Before
		ok = spec.fill == .Backwards || spec.fill == .Both || a.kind == .Transition
	case at >= total:
		phase = .After
		overall = spec.iterations
		ok = spec.fill == .Forwards || spec.fill == .Both
	case:
		phase = .Active
		overall = at / spec.duration
		ok = true
	}
	if overall == math.INF_F64 do overall = 0
	iteration = math.floor(overall)
	t = overall - iteration
	if phase == .After && t == 0 && overall > 0 {
		iteration -= 1
		t = 1
	}
	back := false
	odd := math.mod(iteration, 2) == 1
	switch spec.direction {
	case .Normal:
	case .Reverse: back = true
	case .Alternate: back = odd
	case .Alternate_Reverse: back = !odd
	}
	if back do t = 1 - t
	return
}

// ---- keyframes ----

@(private = "file")
frames_free :: proc(d: ^Document, a: ^Animation) {
	for f in a.frames {
		delete(f.props, d.allocator)
		style_release(d, f.style)
	}
	delete(a.frames, d.allocator)
	a.frames = nil
	a.base_id = 0
}

// Computes the frames against the style the element has without animations.
@(private = "file")
frames_update :: proc(d: ^Document, a: ^Animation, base_style: ^Style) {
	if a.base_id == base_style.id do return
	frames_free(d, a)
	a.base_id = base_style.id
	list := a.own
	if a.kind == .Css {
		k := find_keyframes(a.node, a.spec.name)
		if k == nil do return
		list = k.frames
	}
	parent := flat_parent(a.node)
	parent_style := parent != nil && parent.style != nil ? parent.style : &initial_style
	a.frames = make([]Frame_Style, len(list), d.allocator)
	for k, i in list {
		f := &a.frames[i]
		f.offset = k.offset
		f.easing = k.has_easing ? k.easing : a.kind == .Css ? a.spec.easing : Easing{kind = .Linear}
		f.style = style_new(d, base_style)
		ctx := Value_Ctx{doc = d, node = a.node, s = f.style, parent = parent_style, font_size = f64(base_style.font_size)}
		props := make([dynamic]Prop, 0, 4, d.allocator)
		for phase in 1 ..= 2 do for &decl in k.decls do if prop_phase(decl.prop) == phase {
			apply_decl(&ctx, &decl)
			ctx.font_size = f64(f.style.font_size)
			longhands := shorthand_longhands(decl.prop)
			if decl.prop <= LAST_LONGHAND && len(longhands) == 0 do longhands = {decl.prop}
			for p in longhands do if !slice.contains(props[:], p) do append(&props, p)
		}
		f.props = props[:]
	}
}

@(private = "file")
apply_frames :: proc(a: ^Animation, s, base_style: ^Style, t: f64) {
	done := make([dynamic]Prop, 0, 8, context.temp_allocator)
	for f in a.frames do for p in f.props {
		if slice.contains(done[:], p) do continue
		append(&done, p)
		from, to: ^Frame_Style
		for &g in a.frames do if slice.contains(g.props, p) {
			if g.offset <= t do from = &g
			else if to == nil do to = &g
		}
		x, y := base_style, base_style
		x0, x1 := 0.0, 1.0
		e := a.kind == .Css ? a.spec.easing : Easing{kind = .Linear}
		if from != nil do x, x0, e = from.style, from.offset, from.easing
		if to != nil do y, x1 = to.style, to.offset
		if x0 >= 1 || x1 <= x0 {
			copy_prop(s, x, p)
			continue
		}
		mix_prop(s, x, y, p, ease(e, (t - x0) / (x1 - x0)))
	}
}

// ---- composition ----

@(private = "file")
compose :: proc(d: ^Document, n: ^Node, base_style: ^Style) -> ^Style {
	s := style_new(d, base_style)
	for kind in Animation_Kind do for a in n.rare.animations do if a.kind == kind && !a.dead {
		t, _, _, ok := progress(d, a)
		if !ok do continue
		if a.kind == .Transition {
			mix_prop(s, a.from, a.to, a.prop, ease(a.spec.easing, t))
			continue
		}
		frames_update(d, a, base_style)
		apply_frames(a, s, base_style, a.kind == .Script ? ease(a.spec.easing, t) : t)
	}
	for i in 0 ..< 4 do if Color_Field(i) not_in s.color_set do s.border_color[i] = s.color
	if .Outline not_in s.color_set do s.outline_color = s.color
	return s
}

@(private = "file")
animation_new :: proc(d: ^Document, n: ^Node, kind: Animation_Kind) -> ^Animation {
	a := new(Animation, d.allocator)
	a.id = new_id()
	a.node = n
	a.kind = kind
	a.start, a.held = NAN(), NAN()
	a.reversed = 1
	append(&d.running, a)
	append(&rare_get(n).animations, a)
	request_frame(d)
	return a
}

@(private = "file")
notify :: proc(a: ^Animation, type: Event_Type, elapsed: f64) {
	if a.kind == .Script || a.node == nil do return
	target := a.node
	for target != nil && (.Generated in target.flags) do target = target.parent
	if target == nil || .Destroyed in target.flags do return
	queue_full_event(target, Event{type = type, trusted = true, prop = a.prop, animation_name = a.spec.name, elapsed_time = max(elapsed, 0) / 1000})
}

// Detaches `a` from its node. The memory is freed by the next tick.
@(private = "file")
retire :: proc(a: ^Animation, cancelled: bool) {
	if a.dead do return
	a.dead = true
	if n := a.node; n != nil && n.rare != nil do for x, i in n.rare.animations do if x == a {
		ordered_remove(&n.rare.animations, i)
		break
	}
	if cancelled && a.phase != .After {
		if a.kind == .Transition do notify(a, .Transition_Cancel, 0)
		else if a.phase != .Pending do notify(a, .Animation_Cancel, 0)
	}
	if a.kind != .Script do a.node = nil
}

@(private = "file")
transition_for :: proc(s: ^Style, p: Prop) -> ^Transition {
	#reverse for &t in s.transitions do if t.all || t.prop == p || slice.contains(shorthand_longhands(t.prop), p) do return &t
	return nil
}

@(private = "file")
update_transitions :: proc(d: ^Document, n: ^Node, old, old_base, base_style: ^Style) {
	find :: proc(n: ^Node, p: Prop) -> ^Animation {
		if n.rare != nil do for a in n.rare.animations do if a.kind == .Transition && a.prop == p do return a
		return nil
	}
	if n.rare != nil do for i := len(n.rare.animations) - 1; i >= 0; i -= 1 {
		a := n.rare.animations[i]
		if a.kind == .Transition && transition_for(base_style, a.prop) == nil do retire(a, true)
	}
	if len(base_style.transitions) == 0 do return
	for p in Prop(1) ..= LAST_LONGHAND {
		info := &prop_info[p]
		if info.size == 0 || info.interp == .Discrete && p != .Visibility do continue
		running := find(n, p)
		if running != nil ? prop_equal(running.to, base_style, p) : prop_equal(old_base, base_style, p) do continue
		spec := transition_for(base_style, p)
		if running != nil && (spec == nil || prop_equal(old, base_style, p)) {
			retire(running, true)
			continue
		}
		if spec == nil || max(spec.duration, 0) + spec.delay <= 0 || !can_mix(p, old, base_style) {
			if running != nil do retire(running, true)
			continue
		}
		share := 1.0
		if running != nil {
			// Turning back halfway takes only as long as the way there.
			if prop_equal(running.from, base_style, p) {
				t, _, _, _ := progress(d, running)
				share = clamp(abs(ease(running.spec.easing, t) * running.reversed + 1 - running.reversed), 0, 1)
			}
			retire(running, true)
		}
		a := animation_new(d, n, .Transition)
		a.prop = p
		a.from, a.to = style_retain(old), style_retain(base_style)
		a.reversed = share
		a.spec = {easing = spec.easing, duration = max(spec.duration, 0) * share, delay = spec.delay < 0 ? spec.delay * share : spec.delay, iterations = 1}
		notify(a, .Transition_Run, 0)
	}
}

@(private = "file")
update_css_animations :: proc(d: ^Document, n: ^Node, base_style: ^Style) {
	if n.rare != nil do for a in n.rare.animations do a.seen = false
	for spec in base_style.animations {
		if spec.name == 0 do continue
		found: ^Animation
		if n.rare != nil do for a in n.rare.animations do if a.kind == .Css && !a.seen && a.spec.name == spec.name {
			found = a
			break
		}
		if found == nil {
			if find_keyframes(n, spec.name) == nil do continue
			found = animation_new(d, n, .Css)
		}
		if bool(spec.paused) != !is_nan(found.held) do set_paused(d, found, bool(spec.paused))
		if found.spec != spec do found.base_id = 0
		found.spec = spec
		found.seen = true
	}
	if n.rare != nil do for i := len(n.rare.animations) - 1; i >= 0; i -= 1 {
		a := n.rare.animations[i]
		if a.kind == .Css && !a.seen do retire(a, true)
	}
}

// Called for every restyled node. Takes ownership of `new_` and returns the style to install.
@(private)
animations_update :: proc(d: ^Document, n: ^Node, old, new_: ^Style) -> ^Style {
	entered := .Entered in n.flags
	n.flags -= {.Entered}
	had := n.rare != nil && (len(n.rare.animations) > 0 || n.rare.base_style != nil)
	if !had && len(new_.transitions) == 0 && len(new_.animations) == 0 do return new_
	if new_.display == .None {
		if had {
			for len(n.rare.animations) > 0 do retire(n.rare.animations[len(n.rare.animations) - 1], true)
			style_release(d, n.rare.base_style)
			n.rare.base_style = nil
		}
		return new_
	}
	if old != nil && old.display != .None && !entered {
		old_base := n.rare != nil && n.rare.base_style != nil ? n.rare.base_style : old
		update_transitions(d, n, old, old_base, new_)
	}
	update_css_animations(d, n, new_)
	if n.rare == nil do return new_
	previous := n.rare.base_style
	n.rare.base_style = nil
	defer style_release(d, previous)
	if len(n.rare.animations) == 0 do return new_
	n.rare.base_style = new_
	return compose(d, n, new_)
}

// Once per frame: advances the clocks, queues events and marks the nodes that need a new style.
@(private)
animations_tick :: proc(d: ^Document) {
	for i := 0; i < len(d.running); {
		a := d.running[i]
		if a.dead {
			animation_free(d, a)
			ordered_remove(&d.running, i)
			continue
		}
		i += 1
		if d.hidden do continue
		if is_nan(a.start) && is_nan(a.held) do a.start = d.animation_time
		_, phase, iteration, _ := progress(d, a)
		before := a.phase
		if phase != before {
			run := a.spec.iterations == math.INF_F64 ? 0 : a.spec.duration * a.spec.iterations
			if a.kind == .Transition {
				if before < .Active && phase >= .Active do notify(a, .Transition_Start, -a.spec.delay)
				if phase == .After do notify(a, .Transition_End, a.spec.duration)
			} else {
				if before < .Active && phase >= .Active do notify(a, .Animation_Start, -a.spec.delay)
				if phase == .After do notify(a, .Animation_End, run)
			}
			a.phase = phase
		} else if phase == .Active && iteration != a.iteration do notify(a, .Animation_Iteration, iteration * a.spec.duration)
		a.iteration = iteration
		if phase != .After || before != .After do restyle_node(a.node)
		if phase == .After && before != .After {
			holds := a.spec.fill == .Forwards || a.spec.fill == .Both
			if a.kind == .Transition || !holds && a.kind == .Script do retire(a, false)
			if a.kind == .Script && a.on_finish.call != nil do a.on_finish.call(a.on_finish.data, .Finished)
			continue
		}
		if is_nan(a.held) && phase != .After do request_frame(d)
	}
}

// The style pass composes the animated style again, so inherited values reach the descendants.
@(private = "file")
restyle_node :: proc(node: ^Node) {
	n := node
	for n != nil && (.Generated in n.flags) do n = n.parent
	if n != nil do mark_style(n, {.Style_Inherit})
}

@(private = "file")
animation_free :: proc(d: ^Document, a: ^Animation) {
	frames_free(d, a)
	style_release(d, a.from)
	style_release(d, a.to)
	for k in a.own {
		for decl in k.decls do delete(decl.tokens, d.allocator)
		delete(k.decls, d.allocator)
	}
	delete(a.own, d.allocator)
	free(a, d.allocator)
}

@(private)
animations_cancel :: proc(n: ^Node) {
	if n.rare == nil do return
	for len(n.rare.animations) > 0 {
		a := n.rare.animations[len(n.rare.animations) - 1]
		retire(a, .Destroyed not_in n.flags)
		a.node = nil
	}
}

@(private)
animations_free_all :: proc(d: ^Document) {
	for a in d.running do animation_free(d, a)
	clear(&d.running)
}

// ---- element.animate() ----

// Starts an animation. Frames without an offset spread evenly when all offsets are 0.
animate :: proc(el: ^Element, frames: []Animate_Frame, options: Animate_Options, on_finish := base.Listener(Animation_Outcome){}) -> Animation_Handle {
	d := el.doc
	a := animation_new(d, el, .Script)
	a.spec = {
		easing = options.easing == "" ? Easing{kind = .Linear} : easing_parse(options.easing), duration = options.duration, delay = options.delay,
		iterations = options.iterations == 0 ? 1 : options.iterations, fill = options.fill, direction = options.direction,
	}
	a.on_finish = on_finish
	even := true
	for f in frames do if f.offset != 0 do even = false
	a.own = make([]Keyframe, len(frames), d.allocator)
	for f, i in frames {
		a.own[i] = {offset = even ? (len(frames) == 1 ? 1 : f64(i) / f64(len(frames) - 1)) : f.offset, decls = parse_declarations(f.css, d.allocator)}
		if f.easing != "" do a.own[i].easing, a.own[i].has_easing = easing_parse(f.easing), true
	}
	mark_style(el, {.Style_Inherit})
	return {d, a.id}
}

@(private = "file")
find_animation :: proc(h: Animation_Handle) -> ^Animation {
	if h.doc != nil do for a in h.doc.running do if a.id == h.id && !a.dead do return a
	return nil
}

// el.getAnimations()
get_animations :: proc(el: ^Element, allocator := context.temp_allocator) -> []Animation_Handle {
	style_flush(el.doc)
	if el.rare == nil do return nil
	out := make([]Animation_Handle, len(el.rare.animations), allocator)
	for a, i in el.rare.animations do out[i] = {el.doc, a.id}
	return out
}

animation_is_running :: proc(h: Animation_Handle) -> bool {
	a := find_animation(h)
	return a != nil && a.phase != .After
}

animation_name_of :: proc(h: Animation_Handle) -> Atom {
	a := find_animation(h)
	return a == nil ? 0 : a.spec.name
}

// animation.cancel()
animation_cancel :: proc(h: Animation_Handle) {
	a := find_animation(h)
	if a == nil do return
	restyle_node(a.node)
	retire(a, true)
	if a.on_finish.call != nil do a.on_finish.call(a.on_finish.data, .Cancelled)
}

// animation.finish()
animation_finish :: proc(h: Animation_Handle) {
	a := find_animation(h)
	if a == nil || a.spec.iterations == math.INF_F64 do return
	a.held = NAN()
	a.start = animation_clock(h.doc) - a.spec.delay - a.spec.duration * a.spec.iterations - 1
	request_frame(h.doc)
}

@(private = "file")
set_paused :: proc(d: ^Document, a: ^Animation, paused: bool) {
	if paused {
		if is_nan(a.held) do a.held = local_time(d, a)
	} else if !is_nan(a.held) {
		a.start = d.animation_time - a.held
		a.held = NAN()
		request_frame(d)
	}
}

animation_pause :: proc(h: Animation_Handle) {if a := find_animation(h); a != nil do set_paused(h.doc, a, true)}
animation_play :: proc(h: Animation_Handle) {if a := find_animation(h); a != nil do set_paused(h.doc, a, false)}

// animation.currentTime, in ms
animation_current_time :: proc(h: Animation_Handle) -> f64 {
	a := find_animation(h)
	return a == nil ? 0 : local_time(h.doc, a)
}
animation_set_current_time :: proc(h: Animation_Handle, ms: f64) {
	a := find_animation(h)
	if a == nil do return
	if !is_nan(a.held) do a.held = ms
	else do a.start = h.doc.animation_time - ms
	restyle_node(a.node)
}

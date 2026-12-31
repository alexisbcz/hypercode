// Ported from vscode/src/vs/base/browser/ui/animations/animations.ts (MIT)
// Short effects over a clicked element.
package base_ui

import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:strings"
import "hc:base"
import "hc:dom"

Click_Animation :: enum u8 {
	Confetti = 1,
	Floating_Icons = 2,
	Pulse_Wave = 3,
	Radiant_Lines = 4,
}

// Where an animation plays. All elements are borrowed.
Animation_Target :: struct {
	element:   ^dom.Element,
	rect:      dom.Box, // in the viewport
	container: ^dom.Element,
}

// Captures the animation's position and container before the element can move or be removed.
capture_animation_target :: proc(element: ^dom.Element) -> Animation_Target {
	container := dom.closest(element, ".monaco-workbench")
	return {element, dom.get_bounding_client_rect(element), container if container != nil else element.doc.body}
}

@(private = "file")
confetti_colors := [?]string {
	"var(--vscode-confetti-color1)",
	"var(--vscode-confetti-color2)",
	"var(--vscode-confetti-color3)",
	"var(--vscode-confetti-color4)",
	"var(--vscode-confetti-color5)",
	"var(--vscode-confetti-color6)",
}

// The range in which a confetti value varies.
Confetti_Animation_Range :: struct {
	min, max: f64,
}

Confetti_Animation_Options :: struct {
	launch_duration: Maybe(Confetti_Animation_Range), // time particles take to reach their apex, in milliseconds
	fall_duration:   Maybe(Confetti_Animation_Range), // time particles take to fall from their apex, in milliseconds
	fall_distance:   Maybe(Confetti_Animation_Range), // final downward travel in pixels
}

@(private = "file")
random_in_range :: proc(r: Confetti_Animation_Range) -> f64 {return r.min + rand.float64() * (r.max - r.min)}

// ---- overlays ----

@(private = "file")
Overlay :: struct {
	element: ^dom.Element, // retained
	timer:   base.Timer,
}

@(private = "file")
overlays: [dynamic]^Overlay
@(private = "file")
unregister_window_listener: base.Disposable

@(private = "file")
overlay_destroy :: proc(o: ^Overlay) {
	for v, i in overlays do if v == o {
		unordered_remove(&overlays, i)
		break
	}
	base.clear_timeout(o.timer)
	ui_release_node(cast(^^dom.Node)&o.element)
	free(o, ui_heap())
}

// A fixed-positioned overlay over the target, removed after `duration` milliseconds or with its window.
@(private = "file")
create_overlay :: proc(target: Animation_Target, duration: f64) -> ^dom.Element {
	context.allocator = ui_heap()
	if overlays.allocator.procedure == nil do overlays.allocator = ui_heap()
	if unregister_window_listener.dispose == nil {
		unregister_window_listener = base.event_subscribe(on_will_unregister_window(), nil, proc(_: rawptr, doc: ^dom.Document) {
			#reverse for o in overlays do if o.element.doc == doc do overlay_destroy(o)
		})
	}
	o := new(Overlay)
	o.element = dom.node_retain(append_emmet(target.container, ".animation-overlay"))
	r := target.rect
	dom.style_set_css_text(o.element, fmt.tprintf(
		"position: fixed; left: %vpx; top: %vpx; width: %vpx; height: %vpx; pointer-events: none; overflow: visible; z-index: 10000",
		r.x, r.y, r.w, r.h,
	))
	o.timer = base.set_timeout(duration, o, proc(data: rawptr) {overlay_destroy(cast(^Overlay)data)})
	append(&overlays, o)
	return o.element
}

@(private = "file")
add_particle :: proc(parent: ^dom.Element, css: string, args: ..any) -> ^dom.Element {
	particle := append_emmet(parent, ".animation-particle")
	dom.style_set_css_text(particle, fmt.tprintf(css, ..args))
	return particle
}

@(private = "file")
EASING :: "cubic-bezier(0.4, 0, 0.2, 1)"

@(private = "file")
Frame :: dom.Animate_Frame

@(private = "file")
frame_css :: proc(opacity: f64, transform: string, args: ..any) -> string {
	return fmt.tprintf("opacity: %v; transform: %s", opacity, fmt.tprintf(transform, ..args))
}

// ---- effects ----

// Bounces the element. Each slice holds the values of the steps; a shorter one has no value in the last steps.
// `duration` in milliseconds.
bounce_element :: proc(element: ^dom.Element, scale: []f64 = nil, rotate: []f64 = nil, translate_y: []f64 = nil, duration: f64 = 350) {
	steps := max(len(scale), len(rotate), len(translate_y))
	if steps == 0 do return
	frames := make([]Frame, steps, context.temp_allocator)
	for &frame, i in frames {
		frame.offset = 1 if steps == 1 else f64(i) / f64(steps - 1)
		b := strings.builder_make(context.temp_allocator)
		if i < len(scale) do fmt.sbprintf(&b, " scale(%v)", scale[i])
		if i < len(rotate) do fmt.sbprintf(&b, " rotate(%vdeg)", rotate[i])
		if i < len(translate_y) do fmt.sbprintf(&b, " translateY(%vpx)", translate_y[i])
		if strings.builder_len(b) > 0 do frame.css = fmt.tprintf("transform:%s", strings.to_string(b))
	}
	dom.animate(element, frames, {duration = duration, easing = EASING, fill = .Forwards})
}

// Confetti: independent pixel squares arc upward, drift, and fall.
trigger_confetti_animation :: proc(target: Animation_Target, options := Confetti_Animation_Options{}) {
	PIXEL_SIZE :: 4.0
	FRAME_DURATION :: 40.0
	PARTICLE_COUNT :: 24
	Particle :: struct {
		launch_time, fall_time, peak_x, peak_y, fall_distance, drift_x, flutter_phase, reveal_time: f64,
	}
	js_round :: proc(x: f64) -> f64 {return math.floor(x + 0.5)}

	launch_duration := options.launch_duration.? or_else {210, 290}
	fall_duration := options.fall_duration.? or_else {940, 1220}
	fall_distance := options.fall_distance.? or_else {48, 72}
	overlay := create_overlay(target, launch_duration.max + fall_duration.max + 200)
	rect := target.rect

	particles: [PARTICLE_COUNT]Particle
	duration := 0.0
	for &p in particles {
		p.launch_time, p.fall_time = random_in_range(launch_duration), random_in_range(fall_duration)
		angle := (-150 + rand.float64() * 120) * math.PI / 180
		distance := 24 + rand.float64() * 20
		p.peak_x, p.peak_y = math.cos(angle) * distance, math.sin(angle) * distance * 1.5
		p.fall_distance = random_in_range(fall_distance)
		p.drift_x = (rand.float64() - 0.5) * 16
		p.flutter_phase = rand.float64() * math.PI * 2
		p.reveal_time = 20 + rand.float64() * 140
		duration = max(duration, p.launch_time + p.fall_time)
	}
	frame_count := int(math.ceil(duration / FRAME_DURATION)) + 1
	frames: [PARTICLE_COUNT][]Frame
	for &f in frames do f = make([]Frame, frame_count, context.temp_allocator)
	for i in 0 ..< frame_count {
		time := min(f64(i) * FRAME_DURATION, duration)
		occupied: [PARTICLE_COUNT][2]f64
		occupied_count := 0
		for p, index in particles {
			launch_progress := min(1, time / p.launch_time)
			rise := 1 - (1 - launch_progress) * (1 - launch_progress)
			horizontal_progress := (1 - math.exp(-2 * time / p.launch_time)) / (1 - math.exp(f64(-2)))
			fall_progress := min(1, max(0, (time - p.launch_time) / p.fall_time))
			flutter := math.sin(fall_progress * math.PI * 4 + p.flutter_phase) * PIXEL_SIZE * fall_progress
			x := js_round((p.peak_x * horizontal_progress + p.drift_x * fall_progress + flutter) / PIXEL_SIZE) * PIXEL_SIZE
			y := js_round((p.peak_y * rise + p.fall_distance * math.pow(fall_progress, 1.5)) / PIXEL_SIZE) * PIXEL_SIZE
			opacity := 0 if time < p.reveal_time else 1 - fall_progress
			if opacity > 0 {
				// Separate actual overlaps without imposing lanes or a minimum gap.
				for again := true; again; {
					again = false
					for o in occupied[:occupied_count] do if o == {x, y} do again = true
					if again do x += -PIXEL_SIZE if p.peak_x < 0 else PIXEL_SIZE
				}
				occupied[occupied_count] = {x, y}
				occupied_count += 1
			}
			frames[index][i] = {time / duration, frame_css(opacity, "translate(%vpx, %vpx)", x, y), "steps(1, end)"}
		}
	}

	bounce_element(target.element, scale = {1, 1.3, 1}, rotate = {0, -10, 10, 0})

	left := js_round((rect.x + rect.w / 2) / PIXEL_SIZE) * PIXEL_SIZE - rect.x
	top := js_round((rect.y + rect.h / 2) / PIXEL_SIZE) * PIXEL_SIZE - rect.y
	for f, i in frames {
		particle := add_particle(
			overlay, "position: absolute; width: %vpx; height: %vpx; background-color: %s; left: %vpx; top: %vpx",
			PIXEL_SIZE, PIXEL_SIZE, confetti_colors[i % len(confetti_colors)], left, top,
		)
		dom.add_class(particle, "animation-confetti-particle")
		dom.animate(particle, f, {duration = duration, fill = .Both})
	}
}

@(private = "file")
RING_CSS :: "position: absolute; left: 0; top: 0; width: %vpx; height: %vpx; border-radius: 50%%; border: 2px solid var(--vscode-focusBorder, #007acc); box-sizing: border-box"

// Floating Icons: small icons float upward from the element.
trigger_floating_icons_animation :: proc(target: Animation_Target, icon: base.Theme_Icon) {
	overlay := create_overlay(target, 2000)
	rect := target.rect
	bounce_element(target.element, translate_y = {0, -6, 0})

	class := base.theme_icon_as_class_name(icon, context.temp_allocator)
	for i in 0 ..< 6 {
		step := f64(i % 3)
		el := add_particle(
			overlay, "position: absolute; left: %vpx; top: %vpx; font-size: %vpx; line-height: 1; color: var(--vscode-focusBorder, #007acc)",
			rect.w / 2, rect.h / 2, 12 + step * 2,
		)
		dom.add_class(el, class)

		drift_x := (rand.float64() - 0.5) * 50
		float_y := -50 - step * 10
		rotate1 := (rand.float64() - 0.5) * 20
		rotate2 := (rand.float64() - 0.5) * 40
		MOVED :: "translate(calc(-50%% + %vpx), calc(-50%% + %vpx)) scale(%v) rotate(%vdeg)"
		dom.animate(el, {
			{0, frame_css(0, "translate(-50%%, -50%%) scale(0) rotate(%vdeg)", rotate1), ""},
			{0.3, frame_css(1, MOVED, drift_x * 0.3, float_y * 0.3, 1, (rotate1 + rotate2) * 0.3), ""},
			{0.7, frame_css(1, MOVED, drift_x * 0.7, float_y * 0.7, 1, (rotate1 + rotate2) * 0.7), ""},
			{1, frame_css(0, MOVED, drift_x, float_y, 0.8, rotate2), ""},
		}, {duration = 800 + step * 200, delay = f64(i) * 80, easing = EASING, fill = .Forwards})
	}

	// Expanding ring
	ring := add_particle(overlay, RING_CSS, rect.w, rect.h)
	dom.animate(ring, {{0, "transform: scale(1); opacity: 1", ""}, {1, "transform: scale(2); opacity: 0", ""}}, {
		duration = 500, easing = EASING, fill = .Forwards,
	})
}

// Pulse Wave: expanding rings and sparkle dots radiate from the element center.
trigger_pulse_wave_animation :: proc(target: Animation_Target) {
	overlay := create_overlay(target, 2000)
	rect := target.rect
	bounce_element(target.element, scale = {1, 1.1, 1}, rotate = {0, -12, 0}, duration = 400)

	// Expanding rings
	for i in 0 ..< 2 {
		ring := add_particle(overlay, RING_CSS, rect.w, rect.h)
		dom.animate(ring, {
			{0, "transform: scale(0.8); opacity: 0", ""},
			{0.01, "transform: scale(0.8); opacity: 0.6", ""},
			{1, "transform: scale(2.5); opacity: 0", ""},
		}, {duration = 800, delay = f64(i) * 150, easing = EASING, fill = .Forwards})
	}

	// Sparkle dots
	for i in 0 ..< 6 {
		SIZE :: 3.5
		angle := f64(i) * 60 * math.PI / 180
		distance := 30 + f64(i % 2) * 10
		dot := add_particle(
			overlay, "position: absolute; width: %vpx; height: %vpx; border-radius: 50%%; background-color: #0098ff; left: %vpx; top: %vpx",
			SIZE, SIZE, rect.w / 2 - SIZE / 2, rect.h / 2 - SIZE / 2,
		)
		x, y := math.cos(angle) * distance, math.sin(angle) * distance
		dom.animate(dot, {
			{0, "opacity: 0; transform: scale(0) translate(0, 0)", ""},
			{0.5, frame_css(1, "scale(1) translate(%vpx, %vpx)", x, y), ""},
			{1, frame_css(0, "scale(0) translate(%vpx, %vpx)", x, y), ""},
		}, {duration = 600, delay = 100 + f64(i) * 50, easing = EASING, fill = .Forwards})
	}

	// Background glow
	glow := add_particle(
		overlay, "position: absolute; left: 0; top: 0; width: %vpx; height: %vpx; border-radius: 50%%; background-color: var(--vscode-focusBorder, #007acc)",
		rect.w, rect.h,
	)
	dom.animate(glow, {
		{0, "transform: scale(0.9); opacity: 0", ""},
		{0.01, "transform: scale(0.9); opacity: 0.5", ""},
		{1, "transform: scale(1.5); opacity: 0", ""},
	}, {duration = 500, easing = EASING, fill = .Forwards})
}

// Radiant Lines: lines and dots emanate outward from the element center.
trigger_radiant_lines_animation :: proc(target: Animation_Target) {
	overlay := create_overlay(target, 2000)
	center_x, center_y := target.rect.w / 2, target.rect.h / 2
	bounce_element(target.element, scale = {1, 1.15, 1})

	// Dots at offset angles
	for i in 0 ..< 8 {
		SIZE :: 3.0
		DOT_OPACITY :: 0.7
		START_DISTANCE :: 14.0
		END_DISTANCE :: 30.0
		angle := (f64(i) * 45 + 22.5) * math.PI / 180
		dot := add_particle(
			overlay, "position: absolute; width: %vpx; height: %vpx; border-radius: 50%%; background-color: var(--vscode-editor-foreground, #ffffff); left: %vpx; top: %vpx",
			SIZE, SIZE, center_x - SIZE / 2, center_y - SIZE / 2,
		)
		start_x, start_y := math.cos(angle) * START_DISTANCE, math.sin(angle) * START_DISTANCE
		end_x, end_y := math.cos(angle) * END_DISTANCE, math.sin(angle) * END_DISTANCE
		AT :: "scale(%v) translate(%vpx, %vpx)"
		dom.animate(dot, {
			{0, frame_css(0, AT, 0, start_x, start_y), ""},
			{0.25, frame_css(DOT_OPACITY, AT, 1.2, (start_x + end_x) / 2, (start_y + end_y) / 2), ""},
			{0.5, frame_css(DOT_OPACITY, AT, 1, end_x * 0.8, end_y * 0.8), ""},
			{0.75, frame_css(DOT_OPACITY * 0.5, AT, 1, end_x, end_y), ""},
			{1, frame_css(0, AT, 0.5, end_x, end_y), ""},
		}, {duration = 1100, easing = EASING, fill = .Forwards})
	}

	// Radiant lines
	for i in 0 ..< 8 {
		wrapper := add_particle(
			overlay, "position: absolute; left: %vpx; top: %vpx; width: 0; height: 0; transform: rotate(%vdeg)", center_x, center_y, i * 45,
		)
		line := add_particle(
			wrapper,
			"position: absolute; width: 2px; height: 10px; background-color: var(--vscode-focusBorder, #007acc); left: -1px; top: -22px; transform-origin: bottom center",
		)
		dom.animate(line, {
			{0, "transform: scale(1, 0); opacity: 0.6", ""},
			{0.2, "transform: scale(1, 1); opacity: 0.6", ""},
			{0.6, "transform: scale(1, 1); opacity: 0.6", ""},
			{0.8, "transform: scale(1, 1); opacity: 0.6", ""},
			{1, "transform: scale(0, 0.3); opacity: 0", ""},
		}, {duration = 1200, delay = 150, easing = EASING, fill = .Forwards})
	}
}

// Plays `animation` on a target from capture_animation_target. Floating icons need an icon.
trigger_click_animation :: proc(target: Animation_Target, animation: Click_Animation, icon: Maybe(base.Theme_Icon) = nil) {
	switch animation {
	case .Confetti: trigger_confetti_animation(target)
	case .Floating_Icons: if v, ok := icon.?; ok do trigger_floating_icons_animation(target, v)
	case .Pulse_Wave: trigger_pulse_wave_animation(target)
	case .Radiant_Lines: trigger_radiant_lines_animation(target)
	}
}

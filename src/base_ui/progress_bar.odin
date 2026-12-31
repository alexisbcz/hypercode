// Ported from vscode/src/vs/base/browser/ui/progressbar/{progressbar.ts,progressAccessibilitySignal.ts,progressbar.css} (MIT)
package base_ui

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dom"

PROGRESS_BAR_CSS :: `
.monaco-progress-container {
	width: 100%;
	height: 2px;
	overflow: hidden; /* keep progress bit in bounds */
}

.monaco-progress-container .progress-bit {
	width: 2%;
	height: 2px;
	position: absolute;
	left: 0;
	display: none;
}

.monaco-progress-container.active .progress-bit {
	display: inherit;
}

.monaco-progress-container.discrete .progress-bit {
	left: 0;
	transition: width 100ms linear;
}

.monaco-progress-container.discrete.done .progress-bit {
	width: 100%;
}

.monaco-progress-container.infinite .progress-bit {
	animation-name: progress;
	animation-duration: 4s;
	animation-iteration-count: infinite;
	transform: translate3d(0px, 0px, 0px);
	animation-timing-function: linear;
}

.monaco-progress-container.infinite.infinite-long-running .progress-bit {
	/*
		The more smooth 'linear' timing function can cause
		higher GPU consumption as indicated in
		https://github.com/microsoft/vscode/issues/97900 &
		https://github.com/microsoft/vscode/issues/138396
	*/
	animation-timing-function: steps(100);
}

/**
 * The progress bit has a width: 2% (1/50) of the parent container. The animation moves it from 0% to 100% of
 * that container. Since translateX is relative to the progress bit size, we have to multiple it with
 * its relative size to the parent container:
 * parent width: 5000%
 *    bit width: 100%
 * translateX should be as follow:
 *  50%: 5000% * 50% - 50% (set to center) = 2450%
 * 100%: 5000% * 100% - 100% (do not overflow) = 4900%
 */
@keyframes progress { from { transform: translateX(0%) scaleX(1) } 50% { transform: translateX(2500%) scaleX(3) } to { transform: translateX(4900%) scaleX(1) } }
`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("progressbar", PROGRESS_BAR_CSS)}

// Starts the sound that says that something is in progress, after a delay; it plays until the result is disposed.
Progress_Accessibility_Signal_Scheduler :: struct {
	data:     rawptr,
	schedule: proc(data: rawptr, delay_ms: f64, loop_ms: Maybe(f64)) -> base.Disposable,
}

@(private = "file")
signal_scheduler: Progress_Accessibility_Signal_Scheduler

set_progress_accessibility_signal_scheduler :: proc(scheduler: Progress_Accessibility_Signal_Scheduler) {signal_scheduler = scheduler}

get_progress_accessibility_signal_scheduler :: proc(delay_ms: f64, loop_ms: Maybe(f64) = nil) -> base.Disposable {
	if signal_scheduler.schedule == nil do return {}
	return signal_scheduler.schedule(signal_scheduler.data, delay_ms, loop_ms)
}

// After this time, switch to long-running mode, which throttles the animation to reduce the pressure on the GPU.
// https://github.com/microsoft/vscode/issues/97900 https://github.com/microsoft/vscode/issues/138396
@(private = "file")
LONG_RUNNING_INFINITE_THRESHOLD :: 10000
@(private = "file")
PROGRESS_SIGNAL_DEFAULT_DELAY :: 3000

Progress_Bar_Options :: struct {
	aria_label:              string,
	progress_bar_background: string, // CSS color; "" = the default blue
}

// A progress bar with support for infinite or discrete progress. On the heap.
Progress_Bar :: struct {
	element:            ^dom.Element, // retained
	bit:                ^dom.Element,
	worked:             f64,
	total_work:         Maybe(f64),
	show_delayed_timer: base.Timeout_Timer,
	long_running_timer: base.Timeout_Timer,
	off_timer:          base.Timeout_Timer,
	progress_signal:    base.Disposable,
}

progress_bar_create :: proc(container: ^dom.Element, options := Progress_Bar_Options{}) -> ^Progress_Bar {
	p := new(Progress_Bar, ui_heap())
	label := options.aria_label if strings.trim_space(options.aria_label) != "" else "Progress"
	p.element = dom.node_retain(append_emmet(
		container, ".monaco-progress-container", {"role", "progressbar"}, {"aria-valuemin", "0"}, {"aria-label", label},
	))
	p.bit = append_emmet(p.element, ".progress-bit")
	dom.style_set(p.bit, .Background_Color, options.progress_bar_background if options.progress_bar_background != "" else "#0E70C0")
	return p
}

progress_bar_destroy :: proc(p: ^Progress_Bar) {
	base.timeout_timer_destroy(&p.show_delayed_timer)
	base.timeout_timer_destroy(&p.long_running_timer)
	base.timeout_timer_destroy(&p.off_timer)
	base.dispose(&p.progress_signal)
	ui_release_node(cast(^^dom.Node)&p.element)
	free(p, ui_heap())
}

@(private = "file")
off :: proc(p: ^Progress_Bar) {
	dom.style_set(p.bit, .Width, "inherit")
	dom.style_set_number(p.bit, .Opacity, 1)
	dom.remove_class(p.element, "active", "infinite", "infinite-long-running", "discrete")
	p.worked, p.total_work = 0, nil
	base.timeout_timer_cancel(&p.long_running_timer)
	base.dispose(&p.progress_signal)
}

@(private = "file")
finish :: proc(p: ^Progress_Bar, delayed: bool) {
	dom.add_class(p.element, "done")
	// discrete: let it grow to 100% width and hide afterwards; infinite: let it fade out and hide afterwards
	if dom.has_class(p.element, "infinite") do dom.style_set_number(p.bit, .Opacity, 0)
	else do dom.style_set(p.bit, .Width, "inherit")
	if delayed do base.timeout_timer_cancel_and_set(&p.off_timer, p, proc(data: rawptr) {off(cast(^Progress_Bar)data)}, 200)
	else do off(p)
}

// All work is done.
progress_bar_done :: proc(p: ^Progress_Bar) {finish(p, true)}
// Stops showing progress instantly, without fading out.
progress_bar_stop :: proc(p: ^Progress_Bar) {finish(p, false)}

// Progress that has no total number of work units.
progress_bar_infinite :: proc(p: ^Progress_Bar) {
	dom.style_set(p.bit, .Width, "2%")
	dom.style_set_number(p.bit, .Opacity, 1)
	dom.remove_class(p.element, "discrete", "done", "infinite-long-running")
	dom.add_class(p.element, "active", "infinite")
	base.timeout_timer_cancel_and_set(&p.long_running_timer, p, proc(data: rawptr) {
		dom.add_class((cast(^Progress_Bar)data).element, "infinite-long-running")
	}, LONG_RUNNING_INFINITE_THRESHOLD)
}

// The total number of work units, for progress_bar_worked and progress_bar_set_worked.
progress_bar_total :: proc(p: ^Progress_Bar, value: f64) {
	p.worked, p.total_work = 0, value
	dom.set_attribute(p.element, "aria-valuemax", fmt.tprint(value))
}

progress_bar_has_total :: proc(p: ^Progress_Bar) -> bool {return p.total_work != nil}

// More work has been completed.
progress_bar_worked :: proc(p: ^Progress_Bar, value: f64) {set_worked(p, p.worked + max(1, value))}
// The total amount of work that has been completed; without a total, from 0 to 100.
progress_bar_set_worked :: proc(p: ^Progress_Bar, value: f64) {set_worked(p, max(1, value))}

@(private = "file")
set_worked :: proc(p: ^Progress_Bar, value: f64) {
	total := p.total_work.? or_else 100
	if total == 0 do total = 100
	p.worked = min(total, value)
	dom.remove_class(p.element, "infinite", "infinite-long-running", "done")
	dom.add_class(p.element, "active", "discrete")
	dom.set_attribute(p.element, "aria-valuenow", fmt.tprint(value))
	dom.style_set(p.bit, .Width, fmt.tprintf("%v%%", 100 * (p.worked / total)))
}

// `delay` in milliseconds; nil = at once.
progress_bar_show :: proc(p: ^Progress_Bar, delay: Maybe(f64) = nil) {
	base.timeout_timer_cancel(&p.show_delayed_timer)
	base.dispose(&p.progress_signal)
	p.progress_signal = get_progress_accessibility_signal_scheduler(PROGRESS_SIGNAL_DEFAULT_DELAY)
	if ms, ok := delay.?; ok {
		base.timeout_timer_cancel_and_set(&p.show_delayed_timer, p, proc(data: rawptr) {dom_show((cast(^Progress_Bar)data).element)}, ms)
	} else {
		dom_show(p.element)
	}
}

progress_bar_hide :: proc(p: ^Progress_Bar) {
	dom_hide(p.element)
	base.timeout_timer_cancel(&p.show_delayed_timer)
	base.dispose(&p.progress_signal)
}

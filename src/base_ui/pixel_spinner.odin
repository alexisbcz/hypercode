// Ported from vscode/src/vs/base/browser/ui/pixelSpinner/{pixelSpinner.ts,pixelSpinner.css} (MIT)
package base_ui

import "hc:base"
import "hc:dom"

PIXEL_SPINNER_CSS :: `
.monaco-pixel-spinner {
	display: inline-grid;
	grid-template-columns: repeat(2, 2px);
	grid-template-rows: repeat(3, 2px);
	column-gap: 2px;
	row-gap: 2px;
	place-content: center;
	width: 16px;
	height: 16px;
	color: currentColor;
	pointer-events: none;
	contain: layout style size paint;
	isolation: isolate;
	transform: translateZ(0);
}

.monaco-pixel-spinner .monaco-pixel-spinner-dot {
	display: block;
	width: 2px;
	height: 2px;
	border-radius: 50%;
	background-color: currentColor;
	opacity: 0;
	transform: translateY(-4px);
	animation: monaco-pixel-spinner-dot-cycle 1820ms infinite;
	animation-timing-function: steps(6, jump-none);
}

.monaco-pixel-spinner .monaco-pixel-spinner-dot:nth-child(1) {
	animation-delay: 520ms;
}

.monaco-pixel-spinner .monaco-pixel-spinner-dot:nth-child(2) {
	animation-delay: 650ms;
}

.monaco-pixel-spinner .monaco-pixel-spinner-dot:nth-child(3) {
	animation-delay: 260ms;
}

.monaco-pixel-spinner .monaco-pixel-spinner-dot:nth-child(4) {
	animation-delay: 390ms;
}

.monaco-pixel-spinner .monaco-pixel-spinner-dot:nth-child(5) {
	animation-name: monaco-pixel-spinner-dot-cycle-long;
}

.monaco-pixel-spinner .monaco-pixel-spinner-dot:nth-child(6) {
	animation-name: monaco-pixel-spinner-dot-cycle-short;
	animation-delay: 130ms;
}

@keyframes monaco-pixel-spinner-dot-cycle {
	0% {
		opacity: 0;
		transform: translateY(-4px);
	}
	9.34%, 57.14% {
		opacity: 1;
		transform: translateY(0);
	}
	66.48%, 100% {
		opacity: 0;
		transform: translateY(7px);
	}
}

@keyframes monaco-pixel-spinner-dot-cycle-long {
	0% {
		opacity: 0;
		transform: translateY(-4px);
	}
	9.34%, 64.29% {
		opacity: 1;
		transform: translateY(0);
	}
	73.63%, 100% {
		opacity: 0;
		transform: translateY(7px);
	}
}

@keyframes monaco-pixel-spinner-dot-cycle-short {
	0% {
		opacity: 0;
		transform: translateY(-4px);
	}
	9.34%, 50% {
		opacity: 1;
		transform: translateY(0);
	}
	59.34%, 100% {
		opacity: 0;
		transform: translateY(7px);
	}
}

/* Ring variant: same 2×3 grid layout as the cascading variant, but the
 * highlight travels clockwise around the perimeter of the 6 dots:
 *   [1][2]      1 → 2
 *   [3][4]      ↑   ↓
 *   [5][6]      3   4
 *               ↑   ↓
 *               5 ← 6
 */

.monaco-pixel-spinner.monaco-pixel-spinner-ring .monaco-pixel-spinner-dot {
	animation: monaco-pixel-spinner-ring-pulse 1200ms linear infinite;
	opacity: 0.25;
	transform: none;
	animation-timing-function: steps(4, jump-none);
}

.monaco-pixel-spinner.monaco-pixel-spinner-ring .monaco-pixel-spinner-dot:nth-child(1) {
	animation-delay: 0ms;
}

.monaco-pixel-spinner.monaco-pixel-spinner-ring .monaco-pixel-spinner-dot:nth-child(2) {
	animation-delay: 200ms;
}

.monaco-pixel-spinner.monaco-pixel-spinner-ring .monaco-pixel-spinner-dot:nth-child(3) {
	animation-delay: 1000ms;
}

.monaco-pixel-spinner.monaco-pixel-spinner-ring .monaco-pixel-spinner-dot:nth-child(4) {
	animation-delay: 400ms;
}

.monaco-pixel-spinner.monaco-pixel-spinner-ring .monaco-pixel-spinner-dot:nth-child(5) {
	animation-delay: 800ms;
}

.monaco-pixel-spinner.monaco-pixel-spinner-ring .monaco-pixel-spinner-dot:nth-child(6) {
	animation-delay: 600ms;
}

@keyframes monaco-pixel-spinner-ring-pulse {
	0%, 100% {
		opacity: 0.25;
		transform: none;
	}
	16.67% {
		opacity: 1;
		transform: none;
	}
}

/* Pause all dot animations while the spinner is scrolled out of view. The
 * 'monaco-pixel-spinner-paused' class is toggled from JS by a per-window
 * IntersectionObserver. Continuous CSS animations otherwise force the
 * compositor to do work every vsync even for spinners that are offscreen.
 * Keep this after variant animation shorthands, which reset the play state. */
.monaco-pixel-spinner.monaco-pixel-spinner-paused .monaco-pixel-spinner-dot {
	animation-play-state: paused;
}

/* The system preference stops the dots, except where the workbench enables motion, such as with 'workbench.reduceMotion' off. */
@media (prefers-reduced-motion: reduce) {
	.monaco-pixel-spinner:not(.monaco-enable-motion *) .monaco-pixel-spinner-dot,
	.monaco-pixel-spinner.monaco-pixel-spinner-ring:not(.monaco-enable-motion *) .monaco-pixel-spinner-dot {
		animation: none;
		opacity: 1;
		transform: translateY(0);
	}
}
`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("pixelSpinner", PIXEL_SPINNER_CSS)}

// Names the pixel spinner where an icon is given rather than rendered, such as for the tab of an editor: an icon label shows the
// spinner for it. Elsewhere it is the in-progress icon, standing still.
PIXEL_SPINNER_ICON :: base.Theme_Icon{id = base.CODICON_SESSION_IN_PROGRESS.id + "~spin"}

Pixel_Spinner_Variant :: enum u8 {
	Grid, // six dots in a 2x3 grid that cascade vertically
	Ring, // six dots with a highlight that orbits them
}

Pixel_Spinner_Options :: struct {
	// Set: screen readers announce a busy state with this label. Empty: the spinner is decorative, because an element around it
	// already conveys the busy state.
	aria_label: string,
	variant:    Pixel_Spinner_Variant,
}

Pixel_Spinner :: struct {
	element:            ^dom.Element, // belongs to its parent
	animation_tracking: base.Disposable,
}

@(private = "file")
animation_names := []string {
	"monaco-pixel-spinner-dot-cycle",
	"monaco-pixel-spinner-dot-cycle-long",
	"monaco-pixel-spinner-dot-cycle-short",
	"monaco-pixel-spinner-ring-pulse",
}

// A small pixel-art style spinner in the text color of its parent. Pauses while it is out of view. Destroy it before its element.
pixel_spinner_create :: proc(parent: ^dom.Element, options := Pixel_Spinner_Options{}) -> (spinner: Pixel_Spinner) {
	root := emmet(parent.doc, "span.monaco-pixel-spinner.monaco-pixel-spinner-ring" if options.variant == .Ring else "span.monaco-pixel-spinner")
	if options.aria_label != "" {
		dom.set_attribute(root, "role", "status")
		dom.set_attribute(root, "aria-label", options.aria_label)
	} else {
		dom.set_attribute(root, "aria-hidden", "true")
	}
	for _ in 0 ..< 6 do append_emmet(root, "span.monaco-pixel-spinner-dot")
	spinner.element = dom.append_child(parent, root)
	spinner.animation_tracking = pause_css_animations_when_hidden(root, {
		sync         = {subtree = true, animation_names = animation_names},
		paused_class = "monaco-pixel-spinner-paused",
	})
	return
}

// Ends the tracking; the element stays in its parent.
pixel_spinner_destroy :: proc(s: ^Pixel_Spinner) {
	base.dispose(&s.animation_tracking)
	s.element = nil
}

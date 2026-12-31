// Ported from vscode/src/vs/base/browser/ui/toggle/switch.ts (MIT)
package base_ui

import "hc:base"
import "hc:dom"

@(init, private = "file")
register_switch_css :: proc "contextless" () {register_widget_css("switch", SWITCH_CSS)}

Switch_Options :: struct {
	checked:    bool,
	aria_label: string, // also the hover title unless `title` is given
	title:      Maybe(string),
	no_hover:   bool, // `title: false`: for example when the surrounding element already explains the switch
	disabled:   bool,
}

// A pill switch for a setting that takes effect as soon as it is flipped. Use this rather than a Checkbox when the control
// commits immediately; a checkbox reads as part of a form that is submitted later.
Switch :: struct {
	on_change: base.Emitter(bool), // the new state, when the user flips the switch, not when it is set in code
	dom_node:  ^dom.Element, // retained; append it to a container
	checked:   bool, // read only
	title:     string, // owned
	hover:     base.Disposable,
}

// Free with switch_destroy.
switch_create :: proc(doc: ^dom.Document, options: Switch_Options) -> ^Switch {
	context.allocator = ui_heap()
	s := w_new(Switch)
	s.checked = options.checked
	s.dom_node = dom.node_retain(emmet(doc, "button.monaco-switch", {"type", "button"}, {"role", "switch"}))
	append_emmet(s.dom_node, ".monaco-switch-thumb")
	if d := get_base_layer_hover_delegate(); !options.no_hover && d.setup_delayed_hover != nil {
		s.hover = d.setup_delayed_hover(d.data, s.dom_node, {
			data = s,
			create = proc(data: rawptr) -> Hover_Options {return {content = (^Switch)(data).title, style = .Pointer}},
		}, {})
	}
	switch_set_aria_label(s, options.aria_label, nil if options.no_hover else options.title)
	switch_set_disabled(s, options.disabled)
	apply_switch_state(s)
	dom.add_listener(s.dom_node, .Click, s, proc(data: rawptr, e: ^dom.Event) {
		self := (^Switch)(data)
		event_helper_stop(e, true)
		if switch_is_disabled(self) do return
		self.checked = !self.checked
		apply_switch_state(self)
		base.fire(&self.on_change, self.checked)
	})
	return s
}

switch_destroy :: proc(s: ^Switch) {
	base.dispose(&s.hover)
	base.emitter_destroy(&s.on_change)
	ui_release_node(&s.dom_node)
	w_delete(s.title)
	w_free_later(s)
}

// Does not fire on_change.
switch_set_checked :: proc(s: ^Switch, checked: bool) {
	if s.checked == checked do return
	s.checked = checked
	apply_switch_state(s)
}

switch_is_disabled :: proc(s: ^Switch) -> bool {return dom.has_attribute(s.dom_node, "disabled")}
switch_set_disabled :: proc(s: ^Switch, disabled: bool) {w_bool_attr(s.dom_node, "disabled", disabled)}

// `title` nil: the label.
switch_set_aria_label :: proc(s: ^Switch, aria_label: string, title: Maybe(string) = nil) {
	dom.set_attribute(s.dom_node, "aria-label", aria_label)
	w_assign(&s.title, title.? or_else aria_label)
}

@(private = "file")
apply_switch_state :: proc(s: ^Switch) {
	dom.set_attribute(s.dom_node, "aria-checked", "true" if s.checked else "false")
	dom.toggle_class(s.dom_node, "checked", s.checked)
}

SWITCH_CSS :: `
.monaco-switch {
	position: relative;

	container-type: size;
	flex: 0 0 auto;
	width: var(--vscode-spacing-size280);
	height: var(--vscode-spacing-size160);
	padding: 0;
	border: var(--vscode-strokeThickness) solid transparent;
	border-radius: var(--vscode-cornerRadius-circle);
	background: color-mix(in srgb, var(--vscode-descriptionForeground) 36%, transparent);
	cursor: pointer;
	transition: background-color 120ms ease, border-color 120ms ease;
}

.monaco-switch.checked {
	background: var(--vscode-button-background);
	border-color: var(--vscode-button-background);
}

.monaco-switch:disabled {
	cursor: default;
	opacity: 0.5;
}

.monaco-switch:focus-visible {
	outline: var(--vscode-strokeThickness) solid var(--vscode-focusBorder);
	outline-offset: var(--vscode-spacing-size20);
}

.monaco-switch-thumb {
	position: absolute;
	top: 0;
	bottom: 0;
	left: 0;
	box-sizing: border-box;
	width: 100cqh;
	border: var(--vscode-strokeThickness) solid transparent;
	border-radius: var(--vscode-cornerRadius-circle);
	background-color: var(--vscode-button-foreground);
	background-clip: padding-box;
	transition: left 120ms ease;
}

.monaco-switch.checked .monaco-switch-thumb {
	left: calc(100% - 100cqh);
}

.hc-black .monaco-switch,
.hc-light .monaco-switch,
.vscode-high-contrast .monaco-switch {
	border-color: var(--vscode-contrastBorder);
}

.monaco-reduce-motion .monaco-switch,
.monaco-reduce-motion .monaco-switch-thumb {
	transition: none;
}
`

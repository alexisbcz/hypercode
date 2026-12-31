// Ported from vscode/src/vs/base/browser/ui/hover/hoverWidget.ts (MIT)
package base_ui

import "core:fmt"
import "core:slice"
import "hc:base"
import "hc:dom"

@(init, private = "file")
register_hover_css :: proc "contextless" () {register_widget_css("hoverWidget", HOVER_WIDGET_CSS)}

Hover_Position :: enum u8 {
	Left,
	Right,
	Below,
	Above,
}

// The box of a hover: a focusable container with scrollable contents.
Hover_Widget :: struct {
	container_dom_node: ^dom.Element, // retained
	contents_dom_node:  ^dom.Element,
	scrollbar:          ^Scrollable_Element,
}

// Not attached: append container_dom_node. Free with hover_widget_destroy.
hover_widget_create :: proc(doc: ^dom.Document, fade_in: bool) -> ^Hover_Widget {
	w := w_new(Hover_Widget)
	w.container_dom_node = dom.node_retain(emmet(doc, ".monaco-hover"))
	dom.toggle_class(w.container_dom_node, "fade-in", fade_in)
	w_set_tab_index(w.container_dom_node, 0)
	dom.set_attribute(w.container_dom_node, "role", "tooltip")
	w.contents_dom_node = emmet(doc, ".monaco-hover-content")
	w.scrollbar = dom_scrollable_element_create(w.contents_dom_node, {consume_mouse_wheel_if_scrollbar_is_needed = true})
	dom.append_child(w.container_dom_node, scrollable_element_get_dom_node(w.scrollbar))
	return w
}

hover_widget_destroy :: proc(w: ^Hover_Widget) {
	scrollable_element_destroy(w.scrollbar)
	ui_release_node(&w.container_dom_node)
	w_free_later(w)
}

// Measures again. Call it when the contents or the size changed.
hover_widget_on_contents_changed :: proc(w: ^Hover_Widget) {
	dom_scrollable_element_scan_dom_node(w.scrollbar)
}

// One button in the status bar of a hover.
Hover_Action :: struct {
	action_label:            string,
	action_keybinding_label: string, // "" = none
	action_rendered_label:   string,
	action_container:        ^dom.Element, // retained
	store:                   base.Disposable_Store,
}

// `options` is copied. Free with hover_action_destroy.
hover_action_render :: proc(parent: ^dom.Element, options: Hover_Action_Options, keybinding_label := "") -> ^Hover_Action {
	h := w_new(Hover_Action)
	h.action_label = w_clone(options.label)
	h.action_keybinding_label = w_clone(keybinding_label)
	h.action_rendered_label = w_clone(options.label if keybinding_label == "" else fmt.tprintf("%s (%s)", options.label, keybinding_label))

	h.action_container = dom.node_retain(append_emmet(parent, ".action-container"))
	w_set_tab_index(h.action_container, 0)
	action := append_emmet(h.action_container, "a.action")
	dom.set_attribute(action, "role", "button")
	if options.icon_class != "" {
		icon := append_emmet(action, "span.icon")
		dom.add_class(icon, options.icon_class)
	}
	dom.set_text_utf8(append_emmet(action, "span"), h.action_rendered_label)

	base.store_add(&h.store, click_action(h.action_container, options.data, options.run))
	base.store_add(&h.store, key_down_action(h.action_container, options.data, options.run, {.Enter, .Space}))
	hover_action_set_enabled(h, true)
	return h
}

hover_action_destroy :: proc(h: ^Hover_Action) {
	base.store_destroy(&h.store)
	ui_release_node(&h.action_container)
	w_delete(h.action_label)
	w_delete(h.action_keybinding_label)
	w_delete(h.action_rendered_label)
	w_free_later(h)
}

hover_action_set_enabled :: proc(h: ^Hover_Action, enabled: bool) {
	dom.toggle_class(h.action_container, "disabled", !enabled)
	w_attr(h.action_container, "aria-disabled", "" if enabled else "true")
}

// "" when no hint is wanted. Allocated.
get_hover_accessible_view_hint :: proc(should_have_hint: bool, keybinding := "", allocator := context.allocator) -> string {
	switch {
	case !should_have_hint: return ""
	case keybinding != "": return fmt.aprintf("Inspect this in the accessible view with %s.", keybinding, allocator = allocator)
	}
	return fmt.aprint(
		"Inspect this in the accessible view via the command Open Accessible View which is currently not triggerable via keybinding.",
		allocator = allocator,
	)
}

@(private = "file")
Activation :: struct {
	container: ^dom.Element,
	data:      rawptr,
	run:       proc(data: rawptr, container: ^dom.Element),
	key_codes: []base.Key_Code,
	listener:  base.Disposable,
}

@(private = "file")
activation_disposable :: proc(a: ^Activation) -> base.Disposable {
	return base.to_disposable(a, proc(data: rawptr) {
		self := (^Activation)(data)
		base.dispose(&self.listener)
		delete(self.key_codes, ui_heap())
		w_free_later(self)
	})
}

// Runs on a click on `container`. Dispose the result before or after the container.
click_action :: proc(container: ^dom.Element, data: rawptr, run: proc(data: rawptr, container: ^dom.Element)) -> base.Disposable {
	a := w_new(Activation)
	a^ = {container = container, data = data, run = run}
	a.listener = dom.add_listener(container, .Click, a, proc(user: rawptr, e: ^dom.Event) {
		self := (^Activation)(user)
		event_helper_stop(e, true)
		self.run(self.data, self.container)
	})
	return activation_disposable(a)
}

// Runs when one of the keys is pressed on `container`. `key_codes` is copied.
key_down_action :: proc(container: ^dom.Element, data: rawptr, run: proc(data: rawptr, container: ^dom.Element), key_codes: []base.Key_Code) -> base.Disposable {
	a := w_new(Activation)
	a^ = {container = container, data = data, run = run, key_codes = slice.clone(key_codes, ui_heap())}
	a.listener = dom.add_listener(container, .Key_Down, a, proc(user: rawptr, e: ^dom.Event) {
		self := (^Activation)(user)
		event := standard_keyboard_event(e)
		for code in self.key_codes do if standard_keyboard_event_equals(&event, u32(code)) {
			event_helper_stop(e, true)
			self.run(self.data, self.container)
			return
		}
	})
	return activation_disposable(a)
}

HOVER_WIDGET_CSS :: `
.monaco-hover {
	cursor: default;
	position: absolute;
	overflow: hidden;
	user-select: text;
	box-sizing: border-box;
	line-height: 1.5em;
	white-space: var(--vscode-hover-whiteSpace, normal);
}

.monaco-hover.fade-in {
	animation: fadein 100ms linear;
}

.monaco-hover.hidden {
	display: none;
}

.monaco-hover a:hover:not(.disabled) {
	cursor: pointer;
}

.monaco-hover .hover-contents:not(.html-hover-contents) {
	padding: 4px 8px;
}

.monaco-hover .markdown-hover > .hover-contents:not(.code-hover-contents) {
	max-width: var(--vscode-hover-maxWidth, 500px);
	word-wrap: break-word;
}

.monaco-hover .markdown-hover > .hover-contents:not(.code-hover-contents) hr {
	min-width: 100%;
}

.monaco-hover p,
.monaco-hover .code,
.monaco-hover ul,
.monaco-hover h1,
.monaco-hover h2,
.monaco-hover h3,
.monaco-hover h4,
.monaco-hover h5,
.monaco-hover h6 {
	margin: 8px 0;
}

.monaco-hover h1,
.monaco-hover h2,
.monaco-hover h3,
.monaco-hover h4,
.monaco-hover h5,
.monaco-hover h6 {
	line-height: 1.1;
}

.monaco-hover code {
	font-family: var(--monaco-monospace-font);
}

.monaco-hover hr {
	box-sizing: border-box;
	border-left: 0px;
	border-right: 0px;
	margin-top: 4px;
	margin-bottom: -4px;
	margin-left: -8px;
	margin-right: -8px;
	height: 1px;
}

.monaco-hover p:first-child,
.monaco-hover .code:first-child,
.monaco-hover ul:first-child {
	margin-top: 0;
}

.monaco-hover p:last-child,
.monaco-hover .code:last-child,
.monaco-hover ul:last-child {
	margin-bottom: 0;
}

.monaco-hover ul {
	padding-left: 20px;
}
.monaco-hover ol {
	padding-left: 20px;
}

.monaco-hover li > p {
	margin-bottom: 0;
}

.monaco-hover li > ul {
	margin-top: 0;
}

.monaco-hover code {
	border-radius: 3px;
	padding: 0 0.4em;
}

.monaco-hover .monaco-tokenized-source {
	white-space: var(--vscode-hover-sourceWhiteSpace, pre-wrap);
}

.hover-row.status-bar {
	font-size: 12px;
	line-height: 22px;
}

.hover-row.status-bar .info {
	font-style: italic;
	padding: 0px 8px;
}

.hover-row.status-bar .actions {
	display: flex;
	padding: 0px 8px;
	width: 100%;
	box-sizing: border-box;
	background: var(--vscode-editorHoverWidget-statusBarBackground);
}

.hover-row.status-bar .actions .action-container {
	margin-right: 16px;
	cursor: pointer;
	overflow: hidden;
	text-wrap: nowrap;
	text-overflow: ellipsis;
}

.hover-row.status-bar .actions .action-container .action {
	display: inline-flex;
	align-items: center;
}

.hover-row.status-bar .actions .action-container .action .icon {
	padding-right: 4px;
	font-size: inherit;
}

.hover-row.status-bar .actions .action-container a {
	color: var(--vscode-editorHoverWidget-linkForeground, var(--vscode-textLink-foreground));
	text-decoration: var(--text-link-decoration);
}

.hover-row.status-bar .actions .action-container a .icon.codicon {
	color: var(--vscode-editorHoverWidget-linkForeground, var(--vscode-textLink-foreground));
}

.monaco-hover .markdown-hover .hover-contents .codicon {
	color: inherit;
	font-size: inherit;
	vertical-align: middle;
}

.monaco-hover .hover-contents a.code-link:hover,
.monaco-hover .hover-contents a.code-link {
	color: inherit;
}

.monaco-hover .hover-contents a.code-link:before {
	content: '(';
}

.monaco-hover .hover-contents a.code-link:after {
	content: ')';
}

.monaco-hover .hover-contents a.code-link > span {
	text-decoration: underline;

	border-bottom: 1px solid transparent;
	text-underline-position: under;
	color: var(--vscode-editorHoverWidget-linkForeground, var(--vscode-textLink-foreground));
}

.monaco-hover .hover-contents a.code-link > span:hover {
	color: var(--vscode-editorHoverWidget-linkForeground, var(--vscode-textLink-activeForeground));
}

.monaco-hover .markdown-hover .hover-contents:not(.code-hover-contents):not(.html-hover-contents) span.codicon {
	margin-bottom: 2px;
}

.monaco-hover-content .action-container a {
	user-select: none;
}

.monaco-hover-content .action-container.disabled {
	pointer-events: none;
	opacity: 0.4;
	cursor: default;
}

.monaco-hover .action-container,
.monaco-hover .action,
.monaco-hover button,
.monaco-hover .monaco-button,
.monaco-hover .monaco-text-button,
.monaco-hover [role="button"] {
	user-select: none;
}
`

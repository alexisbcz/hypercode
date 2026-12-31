// Ported from vscode/src/vs/base/browser/ui/keybindingLabel/{keybindingLabel.ts,keybindingLabel.css} (MIT)
package base_ui

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dom"

KEYBINDING_LABEL_CSS :: `
.monaco-keybinding {
	display: flex;
	align-items: center;
	line-height: 10px;
}

.monaco-keybinding > .monaco-keybinding-key {
	display: inline-flex;
	align-items: center;
	border-style: solid;
	border-width: 1px;
	border-radius: 3px;
	justify-content: center;
	min-width: 12px;
	font-size: 11px;
	padding: 3px 5px;
	margin: 0 2px;
}

.monaco-keybinding > .monaco-keybinding-key:first-child {
	margin-left: 0;
}

.monaco-keybinding > .monaco-keybinding-key:last-child {
	margin-right: 0;
}

.monaco-keybinding > .monaco-keybinding-key-separator {
	display: inline-block;
}

.monaco-keybinding > .monaco-keybinding-key-chord-separator {
	width: 6px;
}
`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("keybindingLabel", KEYBINDING_LABEL_CSS)}

Chord_Matches :: struct {
	ctrl_key, shift_key, alt_key, meta_key, key_code: bool,
}

// The keys to highlight, of the first chord and of all other chords.
Keybinding_Matches :: struct {
	first_part, chord_part: Chord_Matches,
}

// CSS colors; "" = not set.
Keybinding_Label_Styles :: struct {
	keybinding_label_background:    string,
	keybinding_label_foreground:    string,
	keybinding_label_border:        string,
	keybinding_label_bottom_border: string,
	keybinding_label_shadow:        string,
}

Keybinding_Label_Options :: struct {
	using styles:               Keybinding_Label_Styles, // borrowed: must outlive the label
	render_unbound_keybindings: bool,
	disable_title:              bool,
}

// Shows a keybinding as keys. On the heap.
Keybinding_Label :: struct {
	element:         ^dom.Element, // retained
	os:              base.Operating_System,
	options:         Keybinding_Label_Options,
	hover:           Managed_Hover,
	rendered:        string, // everything the label was rendered from; owned
	did_ever_render: bool,
}

keybinding_label_create :: proc(container: ^dom.Element, os: base.Operating_System, options := Keybinding_Label_Options{}) -> ^Keybinding_Label {
	l := new(Keybinding_Label, ui_heap())
	l.os, l.options = os, options
	l.element = dom.node_retain(append_emmet(container, ".monaco-keybinding"))
	if options.keybinding_label_foreground != "" do dom.style_set(l.element, .Color, options.keybinding_label_foreground)
	l.hover = w_setup_managed_hover(get_default_hover_delegate(.Mouse), l.element, "")
	return l
}

keybinding_label_destroy :: proc(l: ^Keybinding_Label) {
	managed_hover_dispose(&l.hover)
	delete(l.rendered, ui_heap())
	ui_release_node(cast(^^dom.Node)&l.element)
	free(l, ui_heap())
}

// `keybinding` nil: empty, or "Unbound" with render_unbound_keybindings. Borrowed for the call: unlike upstream the label compares
// what is shown, not the identity of the keybinding.
keybinding_label_set :: proc(l: ^Keybinding_Label, keybinding: ^base.Resolved_Keybinding, matches := Keybinding_Matches{}) {
	chords: []base.Resolved_Chord
	title := ""
	if keybinding != nil {
		chords = keybinding.get_chords(keybinding.data, context.temp_allocator)
		if !l.options.disable_title do title = keybinding.get_aria_label(keybinding.data, context.temp_allocator).? or_else ""
	}
	key := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&key, "%v %v %q", keybinding != nil, matches, title)
	for chord in chords do fmt.sbprintf(&key, " %v %q", chord.modifiers, chord.key_label.? or_else "")
	if l.did_ever_render && l.rendered == strings.to_string(key) do return
	delete(l.rendered, ui_heap())
	l.rendered = strings.clone(strings.to_string(key), ui_heap())
	l.did_ever_render = true

	dom.clear_children(l.element)
	if keybinding != nil {
		for chord, i in chords {
			if i > 0 do dom.append_text(append_emmet(l.element, "span.monaco-keybinding-key-chord-separator"), " ")
			render_chord(l, chord, matches.first_part if i == 0 else matches.chord_part)
		}
		managed_hover_update(l.hover, title)
		dom.set_attribute(l.element, "aria-label", title)
	} else if l.options.render_unbound_keybindings {
		render_key(l, "Unbound", false, "")
	}
}

@(private = "file")
render_chord :: proc(l: ^Keybinding_Label, chord: base.Resolved_Chord, match: Chord_Matches) {
	labels := base.ui_label_provider.modifier_labels[l.os]
	if chord.ctrl_key do render_key(l, labels.ctrl_key, match.ctrl_key, labels.separator)
	if chord.shift_key do render_key(l, labels.shift_key, match.shift_key, labels.separator)
	if chord.alt_key do render_key(l, labels.alt_key, match.alt_key, labels.separator)
	if chord.meta_key do render_key(l, labels.meta_key, match.meta_key, labels.separator)
	if label := chord.key_label.? or_else ""; label != "" do render_key(l, label, match.key_code, "")
}

@(private = "file")
render_key :: proc(l: ^Keybinding_Label, label: string, highlight: bool, separator: string) {
	key := append_emmet(l.element, "span.monaco-keybinding-key.highlight" if highlight else "span.monaco-keybinding-key")
	dom.set_text_utf8(key, label)
	o := &l.options
	if o.keybinding_label_background != "" do dom.style_set(key, .Background_Color, o.keybinding_label_background)
	if o.keybinding_label_border != "" do dom.style_set(key, .Border_Color, o.keybinding_label_border)
	if o.keybinding_label_bottom_border != "" do dom.style_set(key, .Border_Bottom_Color, o.keybinding_label_bottom_border)
	if o.keybinding_label_shadow != "" do dom.style_set(key, .Box_Shadow, fmt.tprintf("inset 0 -1px 0 %s", o.keybinding_label_shadow))
	if separator != "" do dom.set_text_utf8(append_emmet(l.element, "span.monaco-keybinding-key-separator"), separator)
}

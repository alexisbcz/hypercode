// Ported from vscode/src/vs/editor/contrib/inlineProgress/browser/{inlineProgress.ts,inlineProgressWidget.css} (MIT)
//
// The caller tells when the operation ends, instead of passing a promise.
package editor_contrib

import "core:fmt"
import "core:math"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"

@(private = "file")
CSS :: `
.inline-editor-progress-decoration {
	display: inline-block;
	width: 1em;
	height: 1em;
}
.inline-progress-widget {
	display: flex !important;
	justify-content: center;
	align-items: center;
}
.inline-progress-widget .icon {
	font-size: 80% !important;
}
.inline-progress-widget:hover .icon {
	font-size: 90% !important;
	animation: none;
}
.inline-progress-widget:hover .icon::before {
	content: var(--vscode-icon-x-content);
	font-family: var(--vscode-icon-x-font-family);
}
`
@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("editor-contrib-inline-progress", CSS)}

@(private = "file")
SHOW_DELAY :: 500 // milliseconds before showing the progress widget

@(private = "file")
decoration_options: ^ec.Model_Decoration_Options

@(private = "file")
Widget :: struct {
	using widget:  eb.Content_Widget,
	id:            string, // owned
	editor:        ^eb.Code_Editor,
	position:      ec.Position,
	dom_node:      ^dom.Element, // retained
	store:         base.Disposable_Store,
	cancel_data:   rawptr,
	cancel:        proc(data: rawptr),
}

// Must not move while it is in use.
Inline_Progress_Manager :: struct {
	id:             string, // static
	editor:         ^eb.Code_Editor,
	decorations:    eb.Editor_Decorations_Collection,
	show_timer:     base.Timeout_Timer,
	current_widget: ^Widget,
	current:        int, // the operation; 0 = none
	last_operation: int,
	position:       ec.Position,
	title:          string, // owned
	cancel_data:    rawptr,
	cancel:         proc(data: rawptr),
}

inline_progress_manager_init :: proc(m: ^Inline_Progress_Manager, id: string, editor: ^eb.Code_Editor) {
	m.id, m.editor = id, editor
	m.decorations.editor = editor
}

inline_progress_manager_destroy :: proc(m: ^Inline_Progress_Manager) {
	clear_progress(m)
	base.timeout_timer_destroy(&m.show_timer)
	eb.code_editor_decorations_collection_destroy(&m.decorations)
	delete(m.title, editing_heap())
}

// Shows a spinner until inline_progress_manager_end is called with the result, or until the next call. A click calls `cancel`, which
// may end the operation.
inline_progress_manager_begin :: proc(
	m: ^Inline_Progress_Manager,
	position: ec.Position,
	title: string,
	cancel_data: rawptr,
	cancel: proc(data: rawptr),
	delay: f64 = SHOW_DELAY,
) -> (operation: int) {
	clear_progress(m)
	m.last_operation += 1
	m.current = m.last_operation
	m.position, m.cancel_data, m.cancel = position, cancel_data, cancel
	delete(m.title, editing_heap())
	m.title = strings.clone(title, editing_heap())
	base.timeout_timer_cancel_and_set(&m.show_timer, m, show, delay)
	return m.current
}

inline_progress_manager_end :: proc(m: ^Inline_Progress_Manager, operation: int) {
	if m.current != operation || operation == 0 do return
	clear_progress(m)
	m.current = 0
}

@(private = "file")
clear_progress :: proc(m: ^Inline_Progress_Manager) {
	base.timeout_timer_cancel(&m.show_timer)
	eb.editor_decorations_collection_clear(&m.decorations)
	w := m.current_widget
	if w == nil do return
	m.current_widget = nil
	base.store_destroy(&w.store)
	eb.code_editor_remove_content_widget(w.editor, &w.widget)
	dom.remove(w.dom_node)
	dom.node_release(w.dom_node)
	delete(w.id, editing_heap())
	free(w, editing_heap())
}

@(private = "file")
show :: proc(data: rawptr) {
	m := cast(^Inline_Progress_Manager)data
	if !editing_has_model(m.editor) do return
	if decoration_options == nil {
		decoration_options = ec.model_decoration_options_register({
			description       = "inline-progress-widget",
			stickiness        = .Never_Grows_When_Typing_At_Edges,
			show_if_collapsed = true,
			after             = &ec.Injected_Text_Options {
				content                                  = "\u00a0",
				inline_class_name                        = "inline-editor-progress-decoration",
				inline_class_name_affects_letter_spacing = true,
				width_in_em                              = 1,
			},
		})
	}
	range := ec.range_from_positions(m.position)
	if len(eb.editor_decorations_collection_set(&m.decorations, {{range, decoration_options}})) == 0 do return

	w := new(Widget, editing_heap())
	m.current_widget = w
	w.id = strings.concatenate({"editor.widget.inlineProgressWidget.", m.id}, editing_heap())
	w.editor, w.position, w.cancel_data, w.cancel = m.editor, m.position, m.cancel_data, m.cancel
	w.store.items.allocator = editing_heap()

	doc := m.editor.dom_element.doc
	w.dom_node = dom.node_retain(dom.create_element(doc, "div"))
	dom.set_class_name(w.dom_node, "inline-progress-widget")
	dom.set_attribute(w.dom_node, "role", "button")
	dom.set_attribute(w.dom_node, "title", m.title)
	icon := ui.append_emmet(w.dom_node, "span.icon")
	for name in base.theme_icon_as_class_name_array({id = "loading"}, context.temp_allocator) do dom.add_class(icon, name)
	dom.add_class(icon, "codicon-modifier-spin")
	update_size(w)
	base.store_add(&w.store, base.subscribe(&m.editor.on_did_change_configuration, w, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Font_Size] || e.values[.Line_Height] do update_size(cast(^Widget)data)
	}))
	base.store_add(&w.store, dom.add_listener(w.dom_node, .Click, w, proc(data: rawptr, _: ^dom.Event) {
		w := cast(^Widget)data
		w.cancel(w.cancel_data)
	}))

	w.widget = {
		data                = w,
		suppress_mouse_down = true,
		get_id              = proc(data: rawptr) -> string {return (cast(^Widget)data).id},
		get_dom_node        = proc(data: rawptr) -> ^dom.Element {return (cast(^Widget)data).dom_node},
		get_position        = proc(data: rawptr) -> Maybe(eb.Content_Widget_Position) {
			@(static, rodata)
			preference := [?]eb.Content_Widget_Position_Preference{.Exact}
			return eb.Content_Widget_Position{position = (cast(^Widget)data).position, preference = preference[:]}
		},
	}
	eb.code_editor_add_content_widget(w.editor, &w.widget)
	eb.code_editor_layout_content_widget(w.editor, &w.widget)
}

@(private = "file")
update_size :: proc(w: ^Widget) {
	line_height := f64(eb.code_editor_get_options(w.editor).line_height)
	dom.style_set(w.dom_node, .Height, fmt.tprintf("%vpx", line_height))
	dom.style_set(w.dom_node, .Width, fmt.tprintf("%vpx", math.ceil(0.8 * line_height)))
}

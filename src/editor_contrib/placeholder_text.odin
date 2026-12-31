// Ported from vscode/src/vs/editor/contrib/placeholderText/browser/placeholderTextContribution.ts, placeholderText.contribution.ts (MIT)
package editor_contrib

import "base:runtime"
import "hc:base"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

PLACEHOLDER_TEXT_CONTRIBUTION_ID :: "editor.contrib.placeholderText"

// Use the editor option to set the placeholder text.
@(private = "file")
Placeholder_Text :: struct {
	editor:  ^eb.Code_Editor,
	element: ^dom.Element, // nil until there was something to show
	widget:  eb.Overlay_Widget,
	store:   base.Disposable_Store,
}

@(private = "file")
update :: proc(p: ^Placeholder_Text) {
	model := eb.code_editor_get_model(p.editor)
	options := eb.code_editor_get_options(p.editor)
	placeholder := options.placeholder.? or_else ""
	visible := placeholder != "" && model != nil && ec.text_model_get_value_length(model) == 0
	if !visible && p.element == nil do return
	if p.element == nil {
		p.element = dom.node_retain(dom.create_element(eb.code_editor_get_container_dom_node(p.editor).doc, "div"))
		dom.set_class_name(p.element, "editorPlaceholder")
		update_layout(p, eb.code_editor_get_layout_info(p.editor))
		update_font(p)
		p.widget = {
			data         = p,
			get_id       = proc(_: rawptr) -> string {return PLACEHOLDER_TEXT_CONTRIBUTION_ID},
			get_dom_node = proc(data: rawptr) -> ^dom.Element {return (cast(^Placeholder_Text)data).element},
			get_position = proc(_: rawptr) -> Maybe(eb.Overlay_Widget_Position) {return nil},
		}
		eb.code_editor_add_overlay_widget(p.editor, &p.widget)
	}
	dom.style_set(p.element, .Display, "block" if visible else "none")
	dom.set_text_utf8(p.element, placeholder if visible else "")
}

@(private = "file")
update_layout :: proc(p: ^Placeholder_Text, info: ec.Editor_Layout_Info) {
	if p.element == nil do return
	dom.style_set_px(p.element, .Left, f64(info.content_left))
	dom.style_set_px(p.element, .Width, f64(info.content_width) - f64(info.vertical_scrollbar_width))
	dom.style_set_px(p.element, .Top, eb.code_editor_get_top_for_line_number(p.editor, 0))
}

@(private = "file")
update_font :: proc(p: ^Placeholder_Text) {
	if p.element == nil do return
	options := eb.code_editor_get_options(p.editor)
	dom.style_set(p.element, .Font_Family, options.font_family)
	dom.style_set_px(p.element, .Font_Size, options.font_size)
	dom.style_set_px(p.element, .Line_Height, options.line_height)
}

register_placeholder_text :: proc() {
	eb.register_editor_contribution(PLACEHOLDER_TEXT_CONTRIBUTION_ID, proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
		p := new(Placeholder_Text, runtime.heap_allocator())
		p.editor = editor
		p.store.items.allocator = runtime.heap_allocator()
		base.store_add(&p.store, base.subscribe(&editor.on_did_change_configuration, p, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
			p := cast(^Placeholder_Text)data
			if e.values[.Placeholder] do update(p)
			if e.values[.Font_Family] || e.values[.Font_Size] || e.values[.Line_Height] do update_font(p)
		}))
		base.store_add(&p.store, base.subscribe(&editor.on_did_change_model, p, proc(data: rawptr, _: ec.Model_Changed_Event) {update(cast(^Placeholder_Text)data)}))
		base.store_add(&p.store, base.subscribe(&editor.on_did_change_model_content, p, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {update(cast(^Placeholder_Text)data)}))
		base.store_add(&p.store, base.subscribe(&editor.on_did_layout_change, p, proc(data: rawptr, info: ec.Editor_Layout_Info) {
			update_layout(cast(^Placeholder_Text)data, info)
		}))
		update(p)
		return {data = p, dispose = proc(data: rawptr) {
			p := cast(^Placeholder_Text)data
			base.store_destroy(&p.store)
			if p.element != nil {
				eb.code_editor_remove_overlay_widget(p.editor, &p.widget)
				dom.destroy(p.element)
				dom.node_release(p.element)
			}
			free(p, runtime.heap_allocator())
		}}
	}, .Eager)
	platform.register_color("editor.placeholder.foreground", ec.GHOST_TEXT_FOREGROUND, "Foreground color of the placeholder text in the editor.")
}

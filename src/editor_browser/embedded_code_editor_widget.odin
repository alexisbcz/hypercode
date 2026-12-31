// Ported from vscode/src/vs/editor/browser/widget/codeEditor/embeddedCodeEditorWidget.ts (MIT)
//
// `EmbeddedCodeEditorWidget` is a Code_Editor with a parent editor.
package editor_browser

import "base:runtime"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

// The part of Code_Editor that only embedded editors use.
Embedded_Code_Editor_Data :: struct {
	parent_editor:     ^Code_Editor, // nil: not an embedded editor
	overwrite_options: ec.Editor_Options, // owned
	listener:          base.Disposable,
}

// An editor with the options of `parent_editor`, which must live longer, and those in `options` on top. Both options and the
// element are borrowed for the call as in code_editor_create.
embedded_code_editor_create :: proc(
	services: ^platform.Services,
	dom_element: ^dom.Element,
	options: ^ec.Editor_Options,
	widget_options: Code_Editor_Widget_Options,
	parent_editor: ^Code_Editor,
) -> ^Code_Editor {
	construction := Editor_Construction_Options {
		options                   = code_editor_get_raw_options(parent_editor)^,
		overflow_widgets_dom_node = code_editor_get_overflow_widgets_dom_node(parent_editor),
	}
	e := code_editor_create(services, dom_element, &construction, widget_options)
	e.embedded.parent_editor = parent_editor
	// Overwrite parent's options
	code_editor_update_options(e, options)

	e.embedded.listener = base.subscribe(&parent_editor.on_did_change_configuration, e, proc(data: rawptr, _: ec.Configuration_Changed_Event) {
		self := cast(^Code_Editor)data
		self.configuration.update_options(self.configuration.data, code_editor_get_raw_options(self.embedded.parent_editor))
		self.configuration.update_options(self.configuration.data, &self.embedded.overwrite_options)
	})
	return e
}

// nil for an editor that is not embedded.
embedded_code_editor_get_parent_editor :: proc(e: ^Code_Editor) -> ^Code_Editor {return e.embedded.parent_editor}

// Merges into the options that win over those of the parent.
@(private)
embedded_code_editor_mixin_options :: proc(e: ^Code_Editor, new_options: ^ec.Editor_Options) {
	heap := runtime.heap_allocator()
	o := &e.embedded.overwrite_options
	for value, option in new_options.values {
		if value == nil do continue
		into, into_ok := o.values[option].(^base.Js_Object)
		from, from_ok := value.(^base.Js_Object)
		if into_ok && from_ok {
			base.js_object_mixin(into, from)
			continue
		}
		base.js_value_destroy(o.values[option], heap)
		o.values[option] = base.js_value_clone(value, heap)
	}
	if new_options.line_numbers_fn.call != nil do o.line_numbers_fn = new_options.line_numbers_fn
	if new_options.read_only_message != nil do o.read_only_message = new_options.read_only_message
}

@(private)
embedded_code_editor_data_destroy :: proc(d: ^Embedded_Code_Editor_Data) {
	base.dispose(&d.listener)
	for value in d.overwrite_options.values do base.js_value_destroy(value, runtime.heap_allocator())
	d^ = {}
}

// The focused editor, or the one around it if it is embedded. nil = none.
get_outer_editor :: proc(services: ^platform.Services) -> ^Code_Editor {
	s := platform.services_get(services, Code_Editor_Service)
	if s == nil do return nil
	editor := code_editor_service_get_focused_code_editor(s)
	if editor != nil && editor.embedded.parent_editor != nil do return editor.embedded.parent_editor
	return editor
}

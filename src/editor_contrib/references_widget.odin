// Ported from vscode/src/vs/editor/contrib/gotoSymbol/browser/peek/referencesWidget.ts (MIT)
//
// The peek view with a preview of the selected reference and the tree of all references.
package editor_contrib

import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
REFERENCES_WIDGET_CSS :: `
/* -- zone widget */
.monaco-editor .zone-widget .zone-widget-container.reference-zone-widget {
	border-top-width: 1px;
	border-bottom-width: 1px;
}

.monaco-editor .reference-zone-widget .inline {
	display: inline-block;
	vertical-align: top;
}

.monaco-editor .reference-zone-widget .messages {
	height: 100%;
	width: 100%;
	text-align: center;
	padding: 3em 0;
}

.monaco-editor .reference-zone-widget .ref-tree {
	line-height: 23px;
	background-color: var(--vscode-peekViewResult-background);
	color: var(--vscode-peekViewResult-lineForeground);
}

.monaco-editor .reference-zone-widget .ref-tree .reference {
	text-overflow: ellipsis;
	overflow: hidden;
}

.monaco-editor .reference-zone-widget .ref-tree .reference-file {
	display: inline-flex;
	width: 100%;
	height: 100%;
	color: var(--vscode-peekViewResult-fileForeground);
}

.monaco-editor .reference-zone-widget .ref-tree .monaco-list:focus .selected .reference-file {
	color: inherit !important;
}

.monaco-editor .reference-zone-widget .ref-tree .monaco-list:focus .monaco-list-rows > .monaco-list-row.selected:not(.highlighted) {
	background-color: var(--vscode-peekViewResult-selectionBackground);
	color: var(--vscode-peekViewResult-selectionForeground) !important;
}

.monaco-editor .reference-zone-widget .ref-tree .reference-file .count {
	margin-right: 12px;
	margin-left: auto;
}

.monaco-editor .reference-zone-widget .ref-tree .referenceMatch .highlight {
	color: var(--vscode-peekViewResult-fileForeground) !important;
	background-color: var(--vscode-peekViewResult-matchHighlightBackground) !important;
}

.monaco-editor .reference-zone-widget .preview .reference-decoration {
	background-color: var(--vscode-peekViewEditor-matchHighlightBackground);
	border: 2px solid var(--vscode-peekViewEditor-matchHighlightBorder);
	box-sizing: border-box;
}

.monaco-editor .reference-zone-widget .preview .monaco-editor .monaco-editor-background,
.monaco-editor .reference-zone-widget .preview .monaco-editor .inputarea.ime-input {
	background-color: var(--vscode-peekViewEditor-background);
}

.monaco-editor .reference-zone-widget .preview .monaco-editor .margin {
	background-color: var(--vscode-peekViewEditorGutter-background);
}

/* High Contrast Theming */

.monaco-editor.hc-black .reference-zone-widget .ref-tree .reference-file,
.monaco-editor.hc-light .reference-zone-widget .ref-tree .reference-file {
	font-weight: bold;
}

.monaco-editor.hc-black .reference-zone-widget .ref-tree .referenceMatch .highlight,
.monaco-editor.hc-light .reference-zone-widget .ref-tree .referenceMatch .highlight {
	border: 1px dotted var(--vscode-contrastActiveBorder, transparent);
	box-sizing: border-box;
}
/* The tree has its own styles; see package trees. */
.monaco-editor .reference-zone-widget .ref-tree {
	--trees-bg-override: var(--vscode-peekViewResult-background);
	--trees-fg-override: var(--vscode-peekViewResult-lineForeground);
	--trees-bg-muted-override: var(--vscode-list-hoverBackground);
	--trees-selected-bg-override: var(--vscode-list-inactiveSelectionBackground);
	--trees-selected-fg-override: var(--vscode-list-inactiveSelectionForeground, inherit);
	--trees-focus-ring-color-override: var(--vscode-list-focusOutline, transparent);
	--trees-font-family-override: inherit;
	--trees-font-size-override: inherit;
	--trees-border-radius-override: 0px;
	--trees-padding-inline-override: 0px;
	--trees-item-margin-x-override: 0px;
}

.monaco-editor .reference-zone-widget .ref-tree:focus-within {
	--trees-selected-bg-override: var(--vscode-peekViewResult-selectionBackground);
	--trees-selected-fg-override: var(--vscode-peekViewResult-selectionForeground);
}

.monaco-editor.hc-black .reference-zone-widget .ref-tree,
.monaco-editor.hc-light .reference-zone-widget .ref-tree {
	--ref-tree-file-font-weight: bold;
	--ref-tree-highlight-border: 1px dotted var(--vscode-contrastActiveBorder, transparent);
}
`

@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("referencesWidget", REFERENCES_WIDGET_CSS)}

// Highlights the references in the preview and follows edits there.
@(private = "file")
Decorations_Manager :: struct {
	editor:               ^eb.Code_Editor,
	model:                ^References_Model, // borrowed from the widget
	decorations:          base.Js_Map(string, ^One_Reference), // owns the keys
	ignored:              map[^One_Reference]struct{},
	on_model:             base.Disposable,
	on_decorations:       base.Disposable,
	is_moving_references: bool,
}

@(private = "file")
decoration_options: ^ec.Model_Decoration_Options

@(private = "file")
decorations_manager_create :: proc(editor: ^eb.Code_Editor, model: ^References_Model) -> ^Decorations_Manager {
	if decoration_options == nil do decoration_options = ec.model_decoration_options_register({
		description = "reference-decoration",
		stickiness  = .Never_Grows_When_Typing_At_Edges,
		class_name  = "reference-decoration",
	})
	d := new(Decorations_Manager, lf_heap())
	d.editor, d.model = editor, model
	base.js_map_init(&d.decorations, lf_heap())
	d.ignored.allocator = lf_heap()
	d.on_model = base.subscribe(&editor.on_did_change_model, d, proc(data: rawptr, _: ec.Model_Changed_Event) {on_model_changed(cast(^Decorations_Manager)data)})
	on_model_changed(d)
	return d
}

@(private = "file")
decorations_manager_destroy :: proc(d: ^Decorations_Manager) {
	if d == nil do return
	base.dispose(&d.on_model)
	base.dispose(&d.on_decorations)
	eb.code_editor_remove_decorations(d.editor, base.js_map_keys(&d.decorations, context.temp_allocator))
	forget_decorations(d)
	base.js_map_destroy(&d.decorations)
	delete(d.ignored)
	free(d, lf_heap())
}

@(private = "file")
forget_decorations :: proc(d: ^Decorations_Manager) {
	for id in base.js_map_keys(&d.decorations, context.temp_allocator) {
		base.js_map_delete(&d.decorations, id)
		lf_delete(id)
	}
}

@(private = "file")
on_model_changed :: proc(d: ^Decorations_Manager) {
	base.dispose(&d.on_decorations)
	model := eb.code_editor_get_model(d.editor)
	if model == nil do return
	key := lf_uri_key(model.uri)
	for r in d.model.references do if lf_uri_key(r.link.uri) == key {
		add_decorations(d, model, r.parent, key)
		return
	}
}

@(private = "file")
add_decorations :: proc(d: ^Decorations_Manager, model: ^ec.Text_Model, group: ^File_References, key: string) {
	d.on_decorations = base.subscribe(&model.on_did_change_decorations, d, proc(data: rawptr, _: ec.Model_Decorations_Changed_Event) {
		on_decorations_changed(cast(^Decorations_Manager)data)
	})
	Change :: struct {
		d:          ^Decorations_Manager,
		new:        [dynamic]ec.Model_Delta_Decoration,
		references: [dynamic]^One_Reference,
	}
	change := Change{d = d}
	change.new.allocator, change.references.allocator = context.temp_allocator, context.temp_allocator
	for r in group.children {
		if r in d.ignored || lf_uri_key(r.link.uri) != key do continue
		append(&change.new, ec.Model_Delta_Decoration{range = one_reference_get_range(r), options = decoration_options})
		append(&change.references, r)
	}
	eb.code_editor_change_decorations(d.editor, &change, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		change := cast(^Change)data
		ids := accessor.delta_decorations(accessor.data, nil, change.new[:])
		for id, i in ids do if !base.js_map_has(&change.d.decorations, id) {
			base.js_map_set(&change.d.decorations, lf_clone(id), change.references[i])
		}
		delete(ids)
	})
}

@(private = "file")
on_decorations_changed :: proc(d: ^Decorations_Manager) {
	model := eb.code_editor_get_model(d.editor)
	if model == nil do return
	to_remove := make([dynamic]string, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for id, reference in base.js_map_next(&d.decorations, &cursor) {
		new_range, ok := ec.text_model_get_decoration_range(model, id)
		old_range := one_reference_get_range(reference)
		if !ok || new_range == old_range do continue
		if ec.range_spans_multiple_lines(new_range) || old_range.end_column - old_range.start_column != new_range.end_column - new_range.start_column {
			d.ignored[reference] = {}
			append(&to_remove, id)
		} else {
			one_reference_set_range(reference, new_range)
		}
	}
	for id in to_remove do base.js_map_delete(&d.decorations, id)
	eb.code_editor_remove_decorations(d.editor, to_remove[:])
	for id in to_remove do lf_delete(id)
}

// ----------------------------------------------------------------------------------------------------------------------

Reference_Layout_Data :: struct {
	ratio:           f64,
	height_in_lines: f64,
}

reference_layout_data_from_json :: proc(raw: string) -> Reference_Layout_Data {
	data := Reference_Layout_Data{0.7, 18}
	if object, ok := base.json_parse(raw, allocator = context.temp_allocator).(^base.Js_Object); ok {
		if ratio, is_number := base.js_object_get(object, "ratio").(f64); is_number && ratio != 0 do data.ratio = ratio
		if lines, is_number := base.js_object_get(object, "heightInLines").(f64); is_number && lines != 0 do data.height_in_lines = lines
	}
	return data
}

// In the temp allocator.
reference_layout_data_to_json :: proc(data: Reference_Layout_Data) -> string {
	context.allocator = context.temp_allocator
	object := base.js_object_create()
	base.js_object_set(object, "ratio", data.ratio)
	base.js_object_set(object, "heightInLines", data.height_in_lines)
	return base.js_value_stringify(object)
}

Reference_Selection_Source :: enum u8 {
	Editor,
	Tree,
	Title,
}

// The uri is borrowed for the duration of the event.
Reference_Selection_Event :: struct {
	kind:    Reference_Open_Kind,
	source:  Reference_Selection_Source,
	element: Maybe(ec.Location),
}

Reference_Widget :: struct {
	using peek:              Peek_View_Widget, // must be the first field
	default_tree_keyboard_support: bool,
	layout_data:             Reference_Layout_Data,
	on_did_select_reference: base.Emitter(Reference_Selection_Event),
	is_closing:              bool, // whether or not a dispose is already in progress
	// The rest is private.
	life:                    ^Widget_Life,
	model:                   ^References_Model, // retained
	decorations_manager:     ^Decorations_Manager,
	on_range:                base.Disposable,
	on_mouse:                base.Disposable,
	on_theme:                base.Disposable,
	tree:                    ^References_Tree,
	tree_container:          ^dom.Element,
	split_view:              ^ui.Split_View,
	preview:                 ^eb.Code_Editor,
	preview_model_reference: ^base.Promise(^ec.Resolved_Text_Editor_Model),
	preview_not_available:   ^ec.Text_Model, // created when needed
	preview_container:       ^dom.Element,
	message_container:       ^dom.Element,
	dim:                     struct {width, height: f64},
	revealed_reference:      ^One_Reference,
}

// Tells pending work whether the widget still exists.
@(private)
Widget_Life :: struct {
	widget: ^Reference_Widget, // nil once it is disposed
	refs:   int,
}

@(private)
widget_life_retain :: proc(life: ^Widget_Life) -> ^Widget_Life {
	life.refs += 1
	return life
}

@(private)
widget_life_release :: proc(life: ^Widget_Life) {
	life.refs -= 1
	if life.refs == 0 do free(life, lf_heap())
}

reference_widget_create :: proc(services: ^platform.Services, editor: ^eb.Code_Editor, default_tree_keyboard_support: bool, layout_data: Reference_Layout_Data) -> ^Reference_Widget {
	w := new(Reference_Widget, lf_heap())
	w.default_tree_keyboard_support = default_tree_keyboard_support
	w.layout_data = layout_data
	w.life = new(Widget_Life, lf_heap())
	w.life^ = {w, 1}
	w.methods.dispose = widget_dispose
	w.methods.on_width = proc(z: ^Zone_Widget, width: f64) {
		w := cast(^Reference_Widget)z
		do_layout_body(w, w.dim.height, width)
	}
	w.peek_methods.fill_body = fill_body
	w.peek_methods.do_layout_body = do_layout_body
	w.peek_methods.on_title_click = proc(p: ^Peek_View_Widget, e: ^ui.Standard_Mouse_Event) {
		w := cast(^Reference_Widget)p
		if w.preview == nil || eb.code_editor_get_model(w.preview) == nil do return
		event := Reference_Selection_Event{kind = .Side if e.ctrl_key || e.meta_key || e.alt_key else .Open, source = .Title}
		if r := focused_reference(w); r != nil do event.element = ec.Location{r.link.uri, one_reference_get_range(r)}
		base.fire(&w.on_did_select_reference, event)
	}
	peek_view_widget_init(w, services, editor, {
		zone_options           = {show_frame = false, show_arrow = true, is_resizeable = true, is_accessible = true},
		support_on_title_click = true,
	})
	apply_theme(w)
	w.on_theme = base.subscribe(&services.theme.on_did_color_theme_change, w, proc(data: rawptr, _: ^platform.Color_Theme) {
		apply_theme(cast(^Reference_Widget)data)
	})
	peek_view_service_add_exclusive_widget(editor, w)
	zone_widget_create(w)
	return w
}

@(private = "file")
widget_dispose :: proc(z: ^Zone_Widget) {
	w := cast(^Reference_Widget)z
	if w.is_closing do return
	w.is_closing = true
	w.life.widget = nil
	widget_life_release(w.life)
	clean_up_model(w)
	base.dispose(&w.on_theme)
	eb.code_editor_destroy(w.preview)
	w.preview = nil
	if w.preview_not_available != nil do ec.text_model_destroy(w.preview_not_available)
	w.preview_not_available = nil
	references_tree_destroy(w.tree)
	w.tree = nil
	if w.preview_model_reference != nil do base.promise_release(w.preview_model_reference)
	w.preview_model_reference = nil
	if w.split_view != nil do ui.split_view_destroy(w.split_view)
	w.split_view = nil
	base.emitter_destroy(&w.on_did_select_reference)
	peek_view_widget_dispose_base(w)
}

@(private = "file")
apply_theme :: proc(w: ^Reference_Widget) {
	theme := platform.theme_service_get_color_theme(w.services.theme)
	color :: proc(theme: ^platform.Color_Theme, id: string) -> Zone_Widget_Color {
		if c, ok := platform.color_theme_get_color(theme, id).?; ok do return c
		return nil
	}
	or_transparent :: proc(c: Zone_Widget_Color) -> Zone_Widget_Color {return c if c != nil else base.COLOR_TRANSPARENT}
	border := or_transparent(color(theme, PEEK_VIEW_BORDER))
	peek_view_widget_style(w, {
		zone_styles             = {arrow_color = border, frame_color = border},
		header_background_color = or_transparent(color(theme, PEEK_VIEW_TITLE_BACKGROUND)),
		primary_heading_color   = color(theme, PEEK_VIEW_TITLE_FOREGROUND),
		secondary_heading_color = color(theme, PEEK_VIEW_TITLE_INFO_FOREGROUND),
	})
}

reference_widget_show :: proc(w: ^Reference_Widget, where_: ec.Range) {
	zone_widget_show(w, where_, w.layout_data.height_in_lines if w.layout_data.height_in_lines != 0 else 18)
}

reference_widget_focus_on_reference_tree :: proc(w: ^Reference_Widget) {references_tree_focus(w.tree)}
reference_widget_focus_on_preview_editor :: proc(w: ^Reference_Widget) {eb.code_editor_focus(w.preview)}
reference_widget_is_preview_editor_focused :: proc(w: ^Reference_Widget) -> bool {return eb.code_editor_has_text_focus(w.preview)}

@(private = "file")
fill_body :: proc(p: ^Peek_View_Widget, container: ^dom.Element) {
	w := cast(^Reference_Widget)p
	zone_widget_set_css_class(w, "reference-zone-widget")

	// message pane
	w.message_container = ui.append_emmet(container, "div.messages")
	ui.dom_hide(w.message_container)

	w.split_view = ui.split_view_create(container, {orientation = .Horizontal})

	// editor
	w.preview_container = ui.append_emmet(container, "div.preview.inline")
	options: ec.Editor_Options
	scrollbar := lf_js_object(context.temp_allocator)
	base.js_object_set(scrollbar, "verticalScrollbarSize", f64(14))
	base.js_object_set(scrollbar, "horizontal", "auto")
	base.js_object_set(scrollbar, "useShadows", true)
	base.js_object_set(scrollbar, "verticalHasArrows", false)
	base.js_object_set(scrollbar, "horizontalHasArrows", false)
	base.js_object_set(scrollbar, "alwaysConsumeMouseWheel", true)
	minimap := lf_js_object(context.temp_allocator)
	base.js_object_set(minimap, "enabled", false)
	options.values[.Scroll_Beyond_Last_Line] = false
	options.values[.Scrollbar] = scrollbar
	options.values[.Overview_Ruler_Lanes] = f64(2)
	options.values[.Fixed_Overflow_Widgets] = true
	options.values[.Minimap] = minimap
	w.preview = eb.embedded_code_editor_create(w.services, w.preview_container, &options, {}, w.editor)
	ui.dom_hide(w.preview_container)

	// tree
	w.tree_container = ui.append_emmet(container, "div.ref-tree.inline")
	w.tree = references_tree_create(w.services, w.editor.context_key_service, w.tree_container, w.default_tree_keyboard_support)
	w.tree.data = w
	w.tree.on_open = proc(data: rawptr, reference: ^One_Reference, kind: Reference_Open_Kind) {
		// listen on selection and focus
		w := cast(^Reference_Widget)data
		if w.is_closing do return
		model := references_model_retain(w.model) // the listeners may close the widget
		defer references_model_release(model)
		if kind == .Show do lf_ignore(reveal(w, reference, .None))
		base.fire(&w.on_did_select_reference, Reference_Selection_Event{kind, .Tree, ec.Location{reference.link.uri, one_reference_get_range(reference)}})
	}

	// split stuff
	unlimited :: proc(_: rawptr) -> f64 {return max(f64)}
	ui.split_view_add_view(w.split_view, {
		data = w,
		element = w.preview_container,
		get_minimum_size = proc(_: rawptr) -> f64 {return 200},
		get_maximum_size = unlimited,
		layout = proc(data: rawptr, width, _: f64, _: rawptr) {
			w := cast(^Reference_Widget)data
			eb.code_editor_layout(w.preview, ec.Dimension{width, w.dim.height})
		},
	}, ui.Sizing_Distribute{})
	ui.split_view_add_view(w.split_view, {
		data = w,
		element = w.tree_container,
		get_minimum_size = proc(_: rawptr) -> f64 {return 100},
		get_maximum_size = unlimited,
		layout = proc(data: rawptr, width, _: f64, _: rawptr) {
			w := cast(^Reference_Widget)data
			dom.style_set_px(w.tree_container, .Height, w.dim.height)
			dom.style_set_px(w.tree_container, .Width, width)
		},
	}, ui.Sizing_Distribute{})
	base.store_add(&w.disposables, base.subscribe(&w.split_view.on_did_sash_change, w, proc(data: rawptr, _: int) {
		w := cast(^Reference_Widget)data
		if w.dim.width != 0 do w.layout_data.ratio = ui.split_view_get_view_size(w.split_view, 0) / w.dim.width
	}))
	ui.dom_hide(w.tree_container)
}

@(private = "file")
do_layout_body :: proc(p: ^Peek_View_Widget, height, width: f64) {
	w := cast(^Reference_Widget)p
	if w.is_closing || w.split_view == nil do return
	peek_view_widget_do_layout_body_base(w, height, width)
	w.dim = {width, height}
	if w.delegate != nil do w.layout_data.height_in_lines = w.delegate.height_in_lines.? or_else w.layout_data.height_in_lines
	ui.split_view_layout(w.split_view, width)
	ui.split_view_resize_view(w.split_view, 0, width * w.layout_data.ratio)
}

@(private = "file")
Selection_Request :: struct {
	life:      ^Widget_Life,
	model:     ^References_Model, // retained
	reference: ^One_Reference,
	out:       ^base.Promise(struct{}), // may be nil
}

@(private = "file")
selection_request_create :: proc(w: ^Reference_Widget, reference: ^One_Reference, out: ^base.Promise(struct{}) = nil) -> ^Selection_Request {
	r := new(Selection_Request, lf_heap())
	r^ = {widget_life_retain(w.life), references_model_retain(reference.parent.parent), reference, out}
	if out != nil do base.promise_retain(out)
	return r
}

@(private = "file")
selection_request_destroy :: proc(data: rawptr) {
	r := cast(^Selection_Request)data
	widget_life_release(r.life)
	references_model_release(r.model)
	if r.out != nil do base.promise_release(r.out)
	free(r, lf_heap())
}

// Shows it in the preview and selects it in the tree. The caller owns the promise.
reference_widget_set_selection :: proc(w: ^Reference_Widget, selection: ^One_Reference) -> ^base.Promise(struct{}) {
	out := base.promise_create(struct{})
	r := selection_request_create(w, selection, out)
	revealed := reveal(w, selection, .Parent)
	base.promise_then(revealed, r, proc(data: rawptr, _: struct{}, err: base.Error) {
		r := cast(^Selection_Request)data
		if err != nil {
			base.promise_reject(r.out, err)
		} else {
			// show in tree
			if w := r.life.widget; w != nil && w.model == r.model do references_tree_reveal(w.tree, r.reference, true)
			base.promise_resolve(r.out, struct{}{})
		}
		selection_request_destroy(r)
	}, selection_request_destroy)
	base.promise_release(revealed)
	return out
}

@(private = "file")
clean_up_model :: proc(w: ^Reference_Widget) {
	decorations_manager_destroy(w.decorations_manager)
	w.decorations_manager = nil
	base.dispose(&w.on_range)
	base.dispose(&w.on_mouse)
	w.revealed_reference = nil
	if w.tree != nil do references_tree_set_model(w.tree, nil)
	references_model_release(w.model)
	w.model = nil
}

// Retains the model.
reference_widget_set_model :: proc(w: ^Reference_Widget, model: ^References_Model) {
	clean_up_model(w)
	if model == nil do return
	w.model = references_model_retain(model)
	if references_model_is_empty(model) {
		peek_view_widget_set_title(w, "")
		dom.set_text_utf8(w.message_container, "No results")
		ui.dom_show(w.message_container)
		return
	}
	ui.dom_hide(w.message_container)
	w.decorations_manager = decorations_manager_create(w.preview, model)

	// listen on model changes
	w.on_range = base.subscribe(&model.on_did_change_reference_range, w, proc(data: rawptr, _: ^One_Reference) {
		references_tree_refresh((cast(^Reference_Widget)data).tree)
	})
	// listen on editor
	w.on_mouse = base.subscribe(&w.preview.on_mouse_down, w, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		w := cast(^Reference_Widget)data
		if e.event.detail != 2 do return
		range, has_range := e.target.range.?
		element := focused_reference(w)
		if element == nil || !has_range do return
		uri := base.uri_clone(element.link.uri, context.temp_allocator)
		base.fire(&w.on_did_select_reference, Reference_Selection_Event {
			.Side if e.event.ctrl_key || e.event.meta_key || e.event.alt_key else .Open,
			.Editor,
			ec.Location{uri, range},
		})
	})

	// make sure things are rendered
	dom.add_class(w.container, "results-loaded")
	ui.dom_show(w.tree_container)
	ui.dom_show(w.preview_container)
	ui.split_view_layout(w.split_view, w.dim.width)
	references_tree_set_model(w.tree, model)
	reference_widget_focus_on_reference_tree(w)
}

@(private = "file")
focused_reference :: proc(w: ^Reference_Widget) -> ^One_Reference {
	item := references_tree_get_focus(w.tree)
	if item.reference != nil do return item.reference
	return item.group.children[0] if item.group != nil && len(item.group.children) > 0 else nil
}

// Shows it in the preview and fires a `Goto`.
reference_widget_reveal_reference :: proc(w: ^Reference_Widget, reference: ^One_Reference) {
	r := selection_request_create(w, reference)
	p := reveal(w, reference, .Leaf)
	base.promise_then(p, r, proc(data: rawptr, _: struct{}, err: base.Error) {
		r := cast(^Selection_Request)data
		if err != nil {
			base.on_unexpected_error(err)
		} else if w := r.life.widget; w != nil {
			location := ec.Location{r.reference.link.uri, one_reference_get_range(r.reference)}
			base.fire(&w.on_did_select_reference, Reference_Selection_Event{.Goto, .Tree, location})
		}
		selection_request_destroy(r)
	}, selection_request_destroy)
	base.promise_release(p)
}

@(private = "file")
Reveal_In_Tree :: enum u8 {
	None, // the tree shows it already
	Leaf,
	Parent,
}

@(private = "file")
reveal :: proc(w: ^Reference_Widget, reference: ^One_Reference, in_tree: Reveal_In_Tree) -> ^base.Promise(struct{}) {
	// check if there is anything to do...
	if w.revealed_reference == reference do return lf_done()
	w.revealed_reference = reference

	// Update widget header
	uri := reference.link.uri
	if uri.scheme != base.SCHEMAS_IN_MEMORY {
		directory := base.resources_dirname(uri, context.temp_allocator)
		peek_view_widget_set_title(
			w, base.resources_basename_or_authority(uri), platform.label_service_get_uri_label(w.services.labels, directory, {}, context.temp_allocator),
		)
	} else {
		peek_view_widget_set_title(w, "References")
	}

	if in_tree != .None do references_tree_reveal(w.tree, reference, false)

	service := platform.services_get(w.services, ec.Text_Model_Service)
	if service == nil {
		show_preview_not_available(w)
		return lf_done()
	}
	Request :: struct {
		using request: ^Selection_Request,
		document:      ^base.Promise(^ec.Resolved_Text_Editor_Model),
	}
	out := base.promise_create(struct{})
	r := new(Request, lf_heap())
	r^ = {selection_request_create(w, reference, out), service.create_model_reference(service.data, uri)}
	drop :: proc(data: rawptr) {
		r := cast(^Request)data
		if r.document != nil do base.promise_release(r.document)
		selection_request_destroy(r.request)
		free(r, lf_heap())
	}
	base.promise_then(r.document, r, proc(data: rawptr, document: ^ec.Resolved_Text_Editor_Model, err: base.Error) {
		r := cast(^Request)data
		defer drop(r)
		defer base.promise_resolve(r.out, struct{}{})
		w := r.life.widget
		// disposed, or another reference has been chosen meanwhile
		if w == nil || w.model != r.model || w.revealed_reference != r.reference do return
		old := w.preview_model_reference
		w.preview_model_reference = nil
		defer if old != nil do base.promise_release(old)
		if err != nil || document == nil || document.text_editor_model == nil {
			if err != nil do base.on_unexpected_error(err)
			show_preview_not_available(w)
			return
		}
		// show in editor
		model := document.text_editor_model
		scroll_type := ec.Scroll_Type.Smooth if eb.code_editor_get_model(w.preview) == model else .Immediate
		selection := ec.range_collapse_to_start(one_reference_get_range(r.reference))
		w.preview_model_reference = r.document
		r.document = nil
		eb.code_editor_set_model(w.preview, model)
		eb.code_editor_set_selection(w.preview, selection)
		eb.code_editor_reveal_range_in_center(w.preview, selection, scroll_type)
	}, drop)
	return out
}

@(private = "file")
show_preview_not_available :: proc(w: ^Reference_Widget) {
	if w.preview_not_available == nil {
		w.preview_not_available = ec.model_service_create_model(platform.services_get(w.services, ec.Model_Service), string16("no preview available"))
	}
	eb.code_editor_set_model(w.preview, w.preview_not_available)
}

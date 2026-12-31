// Ported from vscode/src/vs/editor/contrib/codelens/browser/codelensWidget.ts (MIT)
package editor_contrib

import "core:fmt"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"

// Collects changes of decorations, to apply them in one step.
@(private)
Code_Lens_Helper :: struct {
	removed: [dynamic]string,
	added:   [dynamic]ec.Model_Delta_Decoration,
	targets: [dynamic]^Code_Lens_Widget, // of the added ones
	indices: [dynamic]int,
}

@(private)
code_lens_helper_make :: proc() -> (h: Code_Lens_Helper) {
	h.removed.allocator = context.temp_allocator
	h.added.allocator = context.temp_allocator
	h.targets.allocator = context.temp_allocator
	h.indices.allocator = context.temp_allocator
	return
}

@(private)
code_lens_helper_commit :: proc(h: ^Code_Lens_Helper, accessor: ^ec.Model_Decorations_Change_Accessor) {
	context.allocator = p2_heap()
	ids := accessor.delta_decorations(accessor.data, h.removed[:], h.added[:])
	for id, i in ids do h.targets[i].decoration_ids[h.indices[i]] = id
	delete(ids)
}

@(private = "file")
Lens_Command :: struct {
	id:      string, // of the link; owned
	command: ec.Command, // owned
}

// The lenses of one line.
@(private)
Code_Lens_Widget :: struct {
	id:             u64, // unique
	editor:         ^eb.Code_Editor,
	model:          ^Code_Lens_Model, // retained, for the items
	items:          []^Code_Lens_Item, // owned slice
	decoration_ids: []string, // one per item; the ids belong to the text model
	owner:          rawptr,
	on_height:      proc(owner: rawptr),
	is_disposed:    bool,

	// The view zone, which reserves the space
	zone:           eb.View_Zone,
	zone_id:        string,
	last_height:    Maybe(f64),

	// The content widget, which shows the lenses
	widget:         eb.Content_Widget,
	widget_id:      string, // owned
	widget_node:    ^dom.Element, // retained; nil until there is something to show
	widget_line:    int,
	is_empty:       bool,
	commands:       [dynamic]Lens_Command,
}

@(private = "file")
last_id: u64

@(private = "file")
decoration_options: ^ec.Model_Decoration_Options

// `items` belong to `model`.
@(private)
code_lens_widget_create :: proc(
	model: ^Code_Lens_Model, items: []^Code_Lens_Item, editor: ^eb.Code_Editor, helper: ^Code_Lens_Helper, zones: eb.View_Zone_Change_Accessor, height: f64,
	owner: rawptr, on_height: proc(owner: rawptr),
) -> ^Code_Lens_Widget {
	w := p2_new(Code_Lens_Widget)
	last_id += 1
	w.id, w.editor, w.owner, w.on_height, w.is_empty = last_id, editor, owner, on_height, true
	w.commands.allocator = p2_heap()
	set_items(w, model, items, helper)

	symbols := make([dynamic]Maybe(ec.Code_Lens), context.temp_allocator)
	range := items[0].symbol.range
	for item in items {
		if item.symbol.command != nil do append(&symbols, item.symbol)
		range = ec.range_plus_range(range, item.symbol.range) // all lenses on this line
	}

	node := dom.create_element(p2_doc(editor), "div")
	dom.node_retain(node)
	w.zone = {
		data                = w,
		after_line_number   = range.start_line_number - 1,
		// As close as possible to the next line
		after_column        = 1 << 30,
		suppress_mouse_down = true,
		height_in_px        = height,
		dom_node            = node,
		on_computed_height  = proc(data: rawptr, computed: f64) {
			self := cast(^Code_Lens_Widget)data
			last, ok := self.last_height.?
			self.last_height = computed
			if ok && last != computed do self.on_height(self.owner)
		},
	}
	w.zone_id = zones.add_zone(zones.data, &w.zone)
	if len(symbols) > 0 {
		show_content_widget(w)
		show_commands(w, symbols[:], false)
	}
	return w
}

// Without `zones` when the view is gone. The memory lives until the end of the current callback.
@(private)
code_lens_widget_dispose :: proc(w: ^Code_Lens_Widget, helper: ^Code_Lens_Helper, zones: Maybe(eb.View_Zone_Change_Accessor)) {
	if w.is_disposed do return
	w.is_disposed = true
	if helper != nil do append(&helper.removed, ..w.decoration_ids)
	delete(w.decoration_ids, p2_heap())
	if accessor, ok := zones.?; ok do accessor.remove_zone(accessor.data, w.zone_id)
	p2_release_node(&w.zone.dom_node)
	if w.widget_node != nil {
		eb.code_editor_remove_content_widget(w.editor, &w.widget)
		p2_release_node(&w.widget_node)
	}
	clear_commands(w)
	delete(w.commands)
	p2_delete(w.widget_id)
	delete(w.items, p2_heap())
	code_lens_model_release(w.model)
	w.items, w.decoration_ids, w.model = nil, nil, nil
	p2_free_later(w)
}

@(private = "file")
set_items :: proc(w: ^Code_Lens_Widget, model: ^Code_Lens_Model, items: []^Code_Lens_Item, helper: ^Code_Lens_Helper) {
	@(static) once: bool
	if !once {
		once = true
		decoration_options = ec.model_decoration_options_register({collapse_on_replace_edit = true, description = "codelens"})
	}
	code_lens_model_retain(model)
	append(&helper.removed, ..w.decoration_ids)
	delete(w.decoration_ids, p2_heap())
	delete(w.items, p2_heap())
	code_lens_model_release(w.model)
	w.model = model
	w.items = make([]^Code_Lens_Item, len(items), p2_heap())
	copy(w.items, items)
	w.decoration_ids = make([]string, len(items), p2_heap())
	for item, i in items {
		append(&helper.added, ec.Model_Delta_Decoration{item.symbol.range, decoration_options})
		append(&helper.targets, w)
		append(&helper.indices, i)
	}
}

@(private)
code_lens_widget_update_symbols :: proc(w: ^Code_Lens_Widget, model: ^Code_Lens_Model, items: []^Code_Lens_Item, helper: ^Code_Lens_Helper) {
	set_items(w, model, items, helper)
}

@(private)
code_lens_widget_is_valid :: proc(w: ^Code_Lens_Widget) -> bool {
	model := eb.code_editor_get_model(w.editor)
	if model == nil do return false
	for id, i in w.decoration_ids {
		range, ok := ec.text_model_get_decoration_range(model, id)
		if ok && ec.range_is_empty(w.items[i].symbol.range) == ec.range_is_empty(range) do return true
	}
	return false
}

@(private)
code_lens_widget_get_line_number :: proc(w: ^Code_Lens_Widget) -> int {
	if model := eb.code_editor_get_model(w.editor); model != nil && len(w.decoration_ids) > 0 {
		if range, ok := ec.text_model_get_decoration_range(model, w.decoration_ids[0]); ok do return range.start_line_number
	}
	return -1
}

@(private)
code_lens_widget_update_height :: proc(w: ^Code_Lens_Widget, height: f64, zones: eb.View_Zone_Change_Accessor) {
	w.zone.height_in_px = height
	zones.layout_zone(zones.data, w.zone_id)
	if w.widget_node != nil do eb.code_editor_layout_content_widget(w.editor, &w.widget)
}

@(private = "file")
is_visible :: proc(w: ^Code_Lens_Widget) -> bool {
	return w.last_height != 0 && dom.has_attribute(w.zone.dom_node, "monaco-visible-view-zone")
}

// The items whose commands are needed now. Their ranges follow the text.
@(private)
code_lens_widget_compute_if_necessary :: proc(w: ^Code_Lens_Widget, model: ^ec.Text_Model) -> []^Code_Lens_Item {
	if !is_visible(w) do return nil
	for id, i in w.decoration_ids do if range, ok := ec.text_model_get_decoration_range(model, id); ok do w.items[i].symbol.range = range
	return w.items
}

// nil: a symbol without an answer
@(private)
code_lens_widget_update_commands :: proc(w: ^Code_Lens_Widget, symbols: []Maybe(ec.Code_Lens)) {
	show_content_widget(w)
	show_commands(w, symbols, true)
}

@(private)
code_lens_widget_update :: proc(w: ^Code_Lens_Widget, zones: eb.View_Zone_Change_Accessor) {
	line := code_lens_widget_get_line_number(w)
	if !code_lens_widget_is_valid(w) || line == -1 do return
	w.zone.after_line_number = line - 1
	zones.layout_zone(zones.data, w.zone_id)
	if w.widget_node != nil {
		w.widget_line = line
		eb.code_editor_layout_content_widget(w.editor, &w.widget)
	}
}

// The command of a link of this widget; borrowed until it changes.
@(private)
code_lens_widget_get_command :: proc(w: ^Code_Lens_Widget, link: ^dom.Element) -> Maybe(ec.Command) {
	if w.widget_node == nil || link.parent != w.widget_node do return nil
	id, _ := dom.get_attribute(link, "id")
	for entry in w.commands do if entry.id == id do return entry.command
	return nil
}

// ---- content widget ----

@(private = "file")
show_content_widget :: proc(w: ^Code_Lens_Widget) {
	if w.widget_node != nil {
		eb.code_editor_layout_content_widget(w.editor, &w.widget)
		return
	}
	last_id += 1
	w.widget_id = fmt.aprintf("codelens.widget-%d", last_id, allocator = p2_heap())
	w.widget_line = w.zone.after_line_number + 1
	w.widget_node = dom.create_element(p2_doc(w.editor), "span")
	dom.node_retain(w.widget_node)
	dom.add_class(w.widget_node, "codelens-decoration")
	w.widget = {
		data                = w,
		suppress_mouse_down = true,
		get_id              = proc(data: rawptr) -> string {return (^Code_Lens_Widget)(data).widget_id},
		get_dom_node        = proc(data: rawptr) -> ^dom.Element {return (^Code_Lens_Widget)(data).widget_node},
		get_position        = proc(data: rawptr) -> Maybe(eb.Content_Widget_Position) {
			@(static, rodata) above := [1]eb.Content_Widget_Position_Preference{.Above}
			self := cast(^Code_Lens_Widget)data
			model := eb.code_editor_get_model(self.editor)
			if model == nil || self.widget_line < 1 || self.widget_line > ec.text_model_get_line_count(model) do return nil
			return eb.Content_Widget_Position {
				position   = ec.Position{self.widget_line, ec.text_model_get_line_first_non_whitespace_column(model, self.widget_line)},
				preference = above[:],
			}
		},
	}
	eb.code_editor_add_content_widget(w.editor, &w.widget)
}

@(private = "file")
clear_commands :: proc(w: ^Code_Lens_Widget) {
	for entry in w.commands {
		p2_delete(entry.id)
		ec.command_destroy(entry.command, p2_heap())
	}
	clear(&w.commands)
}

@(private = "file")
show_commands :: proc(w: ^Code_Lens_Widget, symbols: []Maybe(ec.Code_Lens), animate: bool) {
	clear_commands(w)
	dom.clear_children(w.widget_node)
	has_symbol := false
	for entry, i in symbols {
		symbol, ok := entry.?
		if !ok do continue
		has_symbol = true
		command, has_command := symbol.command.?
		if !has_command do continue
		child: ^dom.Element
		if command.id != "" {
			last_id += 1
			id := fmt.aprintf("c%d", last_id, allocator = p2_heap())
			child = ui.append_emmet(w.widget_node, "a", {"id", id}, {"role", "button"})
			append(&w.commands, Lens_Command{id, ec.command_clone(command, p2_heap())})
		} else {
			child = ui.append_emmet(w.widget_node, "span")
		}
		if command.tooltip != "" do dom.set_attribute(child, "title", command.tooltip)
		title := p2_utf16(command.title)
		for len(title) > 0 && p2_is_white_space(title[0]) do title = title[1:]
		for len(title) > 0 && p2_is_white_space(title[len(title) - 1]) do title = title[:len(title) - 1]
		ui.render_label_with_icons(child, title)
		if i + 1 < len(symbols) do dom.set_text_utf8(ui.append_emmet(w.widget_node, "span"), "\u00a0|\u00a0")
	}
	if !has_symbol {
		// Symbols but no commands
		dom.set_text_utf8(ui.append_emmet(w.widget_node, "span"), "no commands")
		return
	}
	if w.is_empty && animate do dom.add_class(w.widget_node, "fadein")
	w.is_empty = false
}

// Ported from vscode/src/vs/editor/contrib/codeAction/browser/lightBulbWidget.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:math"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

LIGHT_BULB_WIDGET_ID :: "editor.contrib.lightbulbWidget"

@(private = "file")
Gutter_Icon :: enum u8 {
	Lightbulb,
	Auto_Fix,
	AI_Fix,
	AI_Fix_Auto_Fix,
	Sparkle_Filled,
}

@(private = "file")
gutter_icons: [Gutter_Icon]base.Theme_Icon

@(private = "file")
gutter_decorations: [Gutter_Icon]^ec.Model_Decoration_Options

@(private = "file")
GUTTER_ICON_IDS := [Gutter_Icon]string {
	.Lightbulb       = "gutter-lightbulb",
	.Auto_Fix        = "gutter-lightbulb-auto-fix",
	.AI_Fix          = "gutter-lightbulb-sparkle",
	.AI_Fix_Auto_Fix = "gutter-lightbulb-aifix-auto-fix",
	.Sparkle_Filled  = "gutter-lightbulb-sparkle-filled",
}

// How to offer the actions. Actions and trigger are borrowed from the state it was computed from.
Light_Bulb_Info :: struct {
	actions:   ^Code_Action_Set,
	trigger:   ^Code_Action_Trigger,
	icon:      base.Theme_Icon,
	auto_run:  bool,
	title:     string,
	is_gutter: bool,
}

// nil without actions. The title is allocated.
compute_light_bulb_info :: proc(
	actions: ^Code_Action_Set, trigger: ^Code_Action_Trigger, preferred_kb_label, quick_fix_kb_label: string, for_gutter := false, allocator := context.allocator,
) -> Maybe(Light_Bulb_Info) {
	if len(actions.valid_actions) == 0 do return nil
	info := Light_Bulb_Info{actions = actions, trigger = trigger, is_gutter = for_gutter}
	info.auto_run = actions.all_ai_fixes && len(actions.valid_actions) == 1
	kind := gutter_icon_of(actions)
	if for_gutter {
		info.icon = gutter_icons[kind]
	} else {
		switch kind {
		case .Lightbulb: info.icon = base.CODICON_LIGHT_BULB
		case .Auto_Fix: info.icon = base.CODICON_LIGHTBULB_AUTOFIX
		case .AI_Fix: info.icon = base.CODICON_LIGHTBULB_SPARKLE
		case .AI_Fix_Auto_Fix: info.icon = base.CODICON_LIGHTBULB_SPARKLE_AUTOFIX
		case .Sparkle_Filled: info.icon = base.CODICON_SPARKLE_FILLED
		}
	}
	switch {
	case info.auto_run: info.title = fmt.aprintf("Run: %s", actions.valid_actions[0].action.title, allocator = allocator)
	case actions.has_auto_fix && preferred_kb_label != "":
		info.title = fmt.aprintf("Show Code Actions. Preferred Quick Fix Available (%s)", preferred_kb_label, allocator = allocator)
	case !actions.has_auto_fix && quick_fix_kb_label != "": info.title = fmt.aprintf("Show Code Actions (%s)", quick_fix_kb_label, allocator = allocator)
	case: info.title = strings.clone("Show Code Actions", allocator)
	}
	return info
}

@(private = "file")
gutter_icon_of :: proc(actions: ^Code_Action_Set) -> Gutter_Icon {
	switch {
	case actions.all_ai_fixes: return .Sparkle_Filled
	case actions.has_auto_fix: return .AI_Fix_Auto_Fix if actions.has_ai_fix else .Auto_Fix
	case actions.has_ai_fix: return .AI_Fix
	}
	return .Lightbulb
}

// The content is borrowed during the event.
Light_Bulb_Click_Event :: struct {
	x, y:    f64,
	actions: ^Code_Action_Set,
	trigger: ^Code_Action_Trigger,
}

@(private = "file")
Light_Bulb_State :: struct {
	actions:         ^Code_Action_Set, // retained; nil = hidden
	trigger:         Code_Action_Trigger, // owned
	editor_position: ec.Position,
	widget_position: ec.Position,
}

Light_Bulb_Widget :: struct {
	editor:                    ^eb.Code_Editor,
	only_with_empty_selection: bool,
	on_click:                  base.Emitter(Light_Bulb_Click_Event),

	// The rest is private.
	widget:                    eb.Content_Widget,
	dom_node:                  ^dom.Element, // retained
	state:                     Light_Bulb_State,
	gutter_state:              Light_Bulb_State,
	gutter_decoration_id:      string, // owned; "" = none
	icon_classes:              []string, // owned
	store:                     base.Disposable_Store,
}

light_bulb_widget_get :: proc(editor: ^eb.Code_Editor) -> ^Light_Bulb_Widget {
	return cast(^Light_Bulb_Widget)eb.code_editor_get_contribution(editor, LIGHT_BULB_WIDGET_ID)
}

@(private = "file")
state_clear :: proc(s: ^Light_Bulb_State) {
	old := s^
	s^ = {}
	if old.actions == nil do return
	code_action_set_release(old.actions)
	code_action_trigger_destroy(old.trigger)
}

@(private = "file")
state_set :: proc(s: ^Light_Bulb_State, actions: ^Code_Action_Set, trigger: Code_Action_Trigger, editor_position, widget_position: ec.Position) {
	next := Light_Bulb_State{code_action_set_retain(actions), code_action_trigger_clone(trigger), editor_position, widget_position}
	state_clear(s)
	s^ = next
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	w := p2_new(Light_Bulb_Widget)
	w.editor = editor
	w.dom_node = dom.node_retain(ui.emmet(p2_doc(editor), "div.lightBulbWidget", {"role", "listbox"}))
	w.widget = {
		data = w,
		get_id = proc(data: rawptr) -> string {return "LightBulbWidget"},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (^Light_Bulb_Widget)(data).dom_node},
		get_position = proc(data: rawptr) -> Maybe(eb.Content_Widget_Position) {
			@(static, rodata) preference := [1]eb.Content_Widget_Position_Preference{.Exact}
			self := cast(^Light_Bulb_Widget)data
			if self.state.actions == nil do return nil
			return eb.Content_Widget_Position{position = self.state.widget_position, preference = preference[:]}
		},
	}
	eb.code_editor_add_content_widget(editor, &w.widget)

	p2_listen(&w.store, &editor.on_did_change_model_content, w, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		// Cancel when the line in question has been removed
		self := cast(^Light_Bulb_Widget)data
		model := eb.code_editor_get_model(self.editor)
		if model == nil || self.state.editor_position.line_number >= ec.text_model_get_line_count(model) do light_bulb_widget_hide(self)
		if model == nil || self.gutter_state.editor_position.line_number >= ec.text_model_get_line_count(model) do light_bulb_widget_gutter_hide(self)
	})
	base.store_add(&w.store, ui.add_standard_disposable_mouse_listener(w.dom_node, .Mouse_Down, w, proc(data: rawptr, e: ^ui.Standard_Mouse_Event) {
		self := cast(^Light_Bulb_Widget)data
		if self.state.actions == nil do return
		dom.prevent_default(e.browser_event)
		on_click(self, &self.state, self.dom_node, e.posx)
	}))
	p2_dom_listen(&w.store, w.dom_node, .Mouse_Enter, w, proc(data: rawptr, e: ^dom.Event) {
		// The mouse enters the light bulb while its primary button is pressed: hide the light bulb
		if e.buttons & 1 == 1 do light_bulb_widget_hide(cast(^Light_Bulb_Widget)data)
	})
	if editor.services.keybindings != nil {
		p2_listen(&w.store, &editor.services.keybindings.on_did_update_keybindings, w, proc(data: rawptr, _: struct{}) {
			update_title_and_icon(cast(^Light_Bulb_Widget)data)
		})
	}
	p2_listen(&w.store, &editor.on_mouse_down, w, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		self := cast(^Light_Bulb_Widget)data
		element := e.target.element
		if element == nil || self.gutter_state.actions == nil do return
		for id in GUTTER_ICON_IDS do if dom.has_class(element, strings.concatenate({"codicon-", id}, context.temp_allocator)) {
			on_click(self, &self.gutter_state, element, e.event.posx)
			return
		}
	})
	return {data = w, dispose = proc(data: rawptr) {
		self := cast(^Light_Bulb_Widget)data
		base.store_destroy(&self.store)
		base.emitter_destroy(&self.on_click)
		eb.code_editor_remove_content_widget(self.editor, &self.widget)
		remove_gutter_decoration(self)
		state_clear(&self.state)
		state_clear(&self.gutter_state)
		clear_icon_classes(self)
		p2_release_node(&self.dom_node)
		p2_free_later(self)
	}}
}

@(private = "file")
on_click :: proc(w: ^Light_Bulb_Widget, state: ^Light_Bulb_State, element: ^dom.Element, x: f64) {
	r := ui.get_dom_node_page_position(element)
	// Make sure that the focus and the cursor are not lost
	eb.code_editor_focus(w.editor)
	if state.actions == nil do return

	// A bit of extra work to make sure the menu doesn't cover the text of the line
	line_height := f64(eb.code_editor_get_options(w.editor).line_height)
	pad := math.floor(line_height / 3)
	if state.widget_position.line_number < state.editor_position.line_number do pad += line_height

	actions, trigger := code_action_set_retain(state.actions), code_action_trigger_clone(state.trigger)
	base.fire(&w.on_click, Light_Bulb_Click_Event{x, r.top + r.height + pad, actions, &trigger})
	code_action_set_release(actions)
	code_action_trigger_destroy(trigger)
}

light_bulb_widget_update :: proc(w: ^Light_Bulb_Widget, actions: ^Code_Action_Set, trigger: Code_Action_Trigger, at_position: ec.Position) {
	editor := w.editor
	hide_all :: proc(w: ^Light_Bulb_Widget) {
		light_bulb_widget_gutter_hide(w)
		light_bulb_widget_hide(w)
	}
	model := eb.code_editor_get_model(editor)
	options := eb.code_editor_get_options(editor)
	selection, has_selection := eb.code_editor_get_selection(editor).?
	if len(actions.valid_actions) == 0 || w.only_with_empty_selection && !(has_selection && ec.range_is_empty(selection)) ||
	   !eb.code_editor_has_text_focus(editor) || options.lightbulb.enabled == .Off || model == nil {
		hide_all(w)
		return
	}

	position := ec.text_model_validate_position(model, at_position)
	line_number := position.line_number
	line_count := ec.text_model_get_line_count(model)
	space_width := f64(options.font_info.space_width)
	indent := ec.compute_indent_level(ec.text_model_get_line_content(model, line_number), ec.text_model_get_options(model).tab_size)
	line_has_space := space_width * f64(indent) > 22

	is_folded :: proc(e: ^eb.Code_Editor, line: int) -> bool {
		return line > 2 && eb.code_editor_get_top_for_line_number(e, line) == eb.code_editor_get_top_for_line_number(e, line - 1)
	}
	is_line_empty_or_indented :: proc(m: ^ec.Text_Model, line: int) -> bool {
		content := ec.text_model_get_line_content(m, line)
		return len(content) <= 1 || p2_is_white_space(u16(content[0]))
	}

	// Check for glyph margin decorations of any kind
	has_decoration := false
	decorations: for decoration in eb.code_editor_get_line_decorations(editor, line_number, context.temp_allocator) {
		class := decoration.options.glyph_margin_class_name
		if class == "" do continue
		for id in GUTTER_ICON_IDS do if strings.contains(class, strings.concatenate({"codicon-", id}, context.temp_allocator)) do continue decorations
		has_decoration = true
		break
	}

	effective := ec.Position{line_number, 1}
	if !line_has_space {
		switch {
		case line_number > 1 && !is_folded(editor, line_number - 1):
			end_line := line_number == line_count
			previous := is_line_empty_or_indented(model, line_number - 1)
			next := !end_line && is_line_empty_or_indented(model, line_number + 1)
			current := is_line_empty_or_indented(model, line_number)
			// Check above and below. If both are blocked, display the light bulb in the gutter.
			if !next && !previous && !has_decoration {
				state_set(&w.gutter_state, actions, trigger, at_position, effective)
				render_gutter_light_bulb(w)
				light_bulb_widget_hide(w)
				return
			}
			if previous || end_line do effective.line_number -= 1
			else if next || current do effective.line_number += 1
		case line_number == 1 && (line_number == line_count || !is_line_empty_or_indented(model, line_number + 1) && !is_line_empty_or_indented(model, line_number)):
			// Special checks for first line blocked vs. not blocked
			state_set(&w.gutter_state, actions, trigger, at_position, effective)
			if !has_decoration {
				render_gutter_light_bulb(w)
				light_bulb_widget_hide(w)
				return
			}
			light_bulb_widget_gutter_hide(w)
		case line_number < line_count && !is_folded(editor, line_number + 1): effective.line_number += 1
		case f64(position.column) * space_width < 22:
			// Cannot show the light bulb above or below, and inline it would cover the cursor
			light_bulb_widget_hide(w)
			return
		}
		effective.column = 2 if has_one_character(ec.text_model_get_line_content(model, effective.line_number)) else 1
	}

	state_set(&w.state, actions, trigger, at_position, effective)
	if w.gutter_decoration_id != "" do light_bulb_widget_gutter_hide(w)
	update_title_and_icon(w)
	eb.code_editor_layout_content_widget(editor, &w.widget)
}

// /^\S\s*$/
@(private = "file")
has_one_character :: proc(line: string16) -> bool {
	if len(line) == 0 || p2_is_white_space(u16(line[0])) do return false
	for i in 1 ..< len(line) do if !p2_is_white_space(u16(line[i])) do return false
	return true
}

light_bulb_widget_hide :: proc(w: ^Light_Bulb_Widget) {
	if w.state.actions == nil do return
	state_clear(&w.state)
	update_title_and_icon(w)
	eb.code_editor_layout_content_widget(w.editor, &w.widget)
}

light_bulb_widget_gutter_hide :: proc(w: ^Light_Bulb_Widget) {
	if w.gutter_state.actions == nil do return
	remove_gutter_decoration(w)
	state_clear(&w.gutter_state)
	update_title_and_icon(w)
}

@(private = "file")
clear_icon_classes :: proc(w: ^Light_Bulb_Widget) {
	for class in w.icon_classes {
		dom.remove_class(w.dom_node, class)
		p2_delete(class)
	}
	delete(w.icon_classes, p2_heap())
	w.icon_classes = nil
}

@(private = "file")
update_title_and_icon :: proc(w: ^Light_Bulb_Widget) {
	clear_icon_classes(w)
	if w.gutter_state.actions != nil || w.state.actions == nil do return
	services := w.editor.services
	info, ok := compute_light_bulb_info(
		w.state.actions, &w.state.trigger, p2_keybinding_label(services, AUTO_FIX_COMMAND_ID), p2_keybinding_label(services, QUICK_FIX_COMMAND_ID),
		allocator = context.temp_allocator,
	).?
	if !ok do return
	dom.set_attribute(w.dom_node, "title", info.title)
	w.icon_classes = base.theme_icon_as_class_name_array(info.icon, p2_heap())
	for class, i in w.icon_classes {
		w.icon_classes[i] = class
		dom.add_class(w.dom_node, class)
	}
}

// ---- gutter ----

@(private = "file")
render_gutter_light_bulb :: proc(w: ^Light_Bulb_Widget) {
	update_title_and_icon(w)
	eb.code_editor_change_decorations(w.editor, w, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		self := cast(^Light_Bulb_Widget)data
		selection, ok := eb.code_editor_get_selection(self.editor).?
		if !ok do return
		range := ec.Range{selection.start_line_number, 0, selection.start_line_number, 0}
		options := gutter_decoration(gutter_icon_of(self.gutter_state.actions))
		if self.gutter_decoration_id == "" {
			self.gutter_decoration_id = p2_clone(accessor.add_decoration(accessor.data, range, options))
		} else {
			accessor.change_decoration(accessor.data, self.gutter_decoration_id, range)
			accessor.change_decoration_options(accessor.data, self.gutter_decoration_id, options)
		}
	})
}

@(private = "file")
remove_gutter_decoration :: proc(w: ^Light_Bulb_Widget) {
	if w.gutter_decoration_id == "" do return
	eb.code_editor_change_decorations(w.editor, w, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		accessor.remove_decoration(accessor.data, (^Light_Bulb_Widget)(data).gutter_decoration_id)
	})
	p2_delete(w.gutter_decoration_id)
	w.gutter_decoration_id = ""
}

@(private = "file")
gutter_decoration :: proc(kind: Gutter_Icon) -> ^ec.Model_Decoration_Options {
	if gutter_decorations[kind] == nil {
		gutter_decorations[kind] = ec.model_decoration_options_register({
			description             = "codicon-gutter-lightbulb-decoration",
			glyph_margin_class_name = base.theme_icon_as_class_name(gutter_icons[kind], context.temp_allocator),
			glyph_margin            = ec.Model_Decoration_Glyph_Margin_Options{position = .Left},
			stickiness              = .Never_Grows_When_Typing_At_Edges,
		})
	}
	return gutter_decorations[kind]
}

@(private)
register_light_bulb_widget :: proc() {
	PREFIX :: "Icon which spawns code actions menu from the gutter when there is no space in the editor"
	gutter_icons = {
		.Lightbulb       = platform.register_icon(GUTTER_ICON_IDS[.Lightbulb], base.CODICON_LIGHT_BULB, PREFIX + "."),
		.Auto_Fix        = platform.register_icon(GUTTER_ICON_IDS[.Auto_Fix], base.CODICON_LIGHTBULB_AUTOFIX, PREFIX + " and a quick fix is available."),
		.AI_Fix          = platform.register_icon(GUTTER_ICON_IDS[.AI_Fix], base.CODICON_LIGHTBULB_SPARKLE, PREFIX + " and an AI fix is available."),
		.AI_Fix_Auto_Fix = platform.register_icon(GUTTER_ICON_IDS[.AI_Fix_Auto_Fix], base.CODICON_LIGHTBULB_SPARKLE_AUTOFIX, PREFIX + " and an AI fix and a quick fix is available."),
		.Sparkle_Filled  = platform.register_icon(GUTTER_ICON_IDS[.Sparkle_Filled], base.CODICON_SPARKLE_FILLED, PREFIX + " and an AI fix and a quick fix is available."),
	}
	eb.register_editor_contribution(LIGHT_BULB_WIDGET_ID, create, .Lazy)
}

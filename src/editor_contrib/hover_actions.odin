// Ported from vscode/src/vs/editor/contrib/hover/browser/{hoverActions,hoverContribution}.ts (MIT)
package editor_contrib

import "core:fmt"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
Focus_Behavior :: enum u8 {
	Focus_If_Visible,
	No_Auto_Focus,
	Auto_Focus_Immediately,
}

@(private = "file")
SHOW_HOVER_ARGUMENTS :: `{
	"type": "object",
	"properties": {
		"focus": {
			"description": "Controls if and when the hover should take focus upon being triggered by this action.",
			"enum": ["noAutoFocus", "focusIfVisible", "autoFocusImmediately"],
			"enumDescriptions": [
				"The hover will not automatically take focus.",
				"The hover will take focus only if it is already visible.",
				"The hover will automatically take focus when it appears."
			],
			"default": "focusIfVisible"
		}
	}
}`

@(private = "file")
show_or_focus_hover :: proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
	c := content_hover_controller_get(editor)
	if c == nil || !eb.code_editor_has_model(editor) do return nil
	behavior: Focus_Behavior
	if o, ok := args.(^base.Js_Object); ok && o != nil {
		switch v in base.js_object_get(o, "focus") {
		case string:
			switch v {
			case "noAutoFocus": behavior = .No_Auto_Focus
			case "autoFocusImmediately": behavior = .Auto_Focus_Immediately
			}
		case bool: if v do behavior = .Auto_Focus_Immediately
		case base.Js_Null, f64, ^base.Js_Array, ^base.Js_Object:
		}
	}
	is_accessible := eb.code_editor_get_options(editor).accessibility_support == .Enabled
	is_visible := content_hover_controller_is_hover_visible(c)
	if is_visible && behavior != .No_Auto_Focus {
		content_hover_controller_focus(c)
		return nil
	}
	focus := is_accessible || !is_visible && behavior == .Auto_Focus_Immediately
	content_hover_controller_show_content_hover(c, ec.range_from_positions(p2_position(editor)), .Immediate, .Keyboard, focus)
	return nil
}

@(private = "file")
Preview_Hover :: struct {
	services: ^platform.Services,
	editor:   ^eb.Code_Editor,
	range:    ec.Range,
}

@(private = "file")
show_definition_preview_hover :: proc(_: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	position, ok := eb.code_editor_get_position(editor).?
	definitions := go_to_definition_at_position_get(editor)
	if !ok || definitions == nil || content_hover_controller_get(editor) == nil do return nil
	p := p2_new(Preview_Hover)
	p^ = {services, editor, ec.range_from_positions(position)}
	finding := go_to_definition_at_position_start_find_definition_from_cursor(definitions, position)
	base.promise_then(finding, p, proc(data: rawptr, _: struct{}, err: base.Error) {
		self := cast(^Preview_Hover)data
		if err == nil && p2_editor_is_alive(self.services, self.editor) {
			if c := content_hover_controller_get(self.editor); c != nil do content_hover_controller_show_content_hover(c, self.range, .Immediate, .Keyboard, true)
		}
		free(self, p2_heap())
	}, proc(data: rawptr) {free(data, p2_heap())})
	base.promise_release(finding)
	return nil
}

@(private = "file")
update_verbosity :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
	c := content_hover_controller_get(editor)
	if c == nil do return nil
	index, focus := content_hover_controller_focused_hover_part_index(c), false
	if o, ok := args.(^base.Js_Object); ok && o != nil {
		if value, is_number := base.js_object_get(o, "index").(f64); is_number do index = int(value)
		focus = base.js_object_get(o, "focus").(bool) or_else false
	}
	content_hover_controller_update_verbosity_level(c, (^ec.Hover_Verbosity_Action)(data)^, index, focus)
	return nil
}

@(private = "file")
Scroll_Action :: struct {
	id, label, description: string,
	key, alternative:       u32,
	to:                     Hover_Scroll,
}

@(private = "file")
scroll_actions := [?]Scroll_Action {
	{SCROLL_UP_HOVER_ACTION_ID, "Scroll Up Hover", "Scroll up the editor hover.", u32(base.Key_Code.Up_Arrow), 0, .Up},
	{SCROLL_DOWN_HOVER_ACTION_ID, "Scroll Down Hover", "Scroll down the editor hover.", u32(base.Key_Code.Down_Arrow), 0, .Down},
	{SCROLL_LEFT_HOVER_ACTION_ID, "Scroll Left Hover", "Scroll left the editor hover.", u32(base.Key_Code.Left_Arrow), 0, .Left},
	{SCROLL_RIGHT_HOVER_ACTION_ID, "Scroll Right Hover", "Scroll right the editor hover.", u32(base.Key_Code.Right_Arrow), 0, .Right},
	{PAGE_UP_HOVER_ACTION_ID, "Page Up Hover", "Page up the editor hover.", u32(base.Key_Code.Page_Up), base.KEY_MOD_ALT | u32(base.Key_Code.Up_Arrow), .Page_Up},
	{PAGE_DOWN_HOVER_ACTION_ID, "Page Down Hover", "Page down the editor hover.", u32(base.Key_Code.Page_Down), base.KEY_MOD_ALT | u32(base.Key_Code.Down_Arrow), .Page_Down},
	{GO_TO_TOP_HOVER_ACTION_ID, "Go To Top Hover", "Go to the top of the editor hover.", u32(base.Key_Code.Home), base.KEY_MOD_CTRL_CMD | u32(base.Key_Code.Up_Arrow), .Top},
	{GO_TO_BOTTOM_HOVER_ACTION_ID, "Go To Bottom Hover", "Go to the bottom of the editor hover.", u32(base.Key_Code.End), base.KEY_MOD_CTRL_CMD | u32(base.Key_Code.Down_Arrow), .Bottom},
}

@(private = "file")
increase := ec.Hover_Verbosity_Action.Increase

@(private = "file")
decrease := ec.Hover_Verbosity_Action.Decrease

@(private)
register_hover :: proc() {
	register_content_hover_controller()
	register_glyph_hover_controller()
	register_get_hover()

	K :: base.KEY_MOD_CTRL_CMD
	eb.register_editor_action({
		id       = SHOW_OR_FOCUS_HOVER_ACTION_ID,
		label    = "Show or Focus Hover",
		metadata = p2_metadata("Show or focus the editor hover which shows documentation, references, and other content for a symbol at the current cursor position.", SHOW_HOVER_ARGUMENTS),
		kb_opts  = {{
			kb_expr = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_FOCUS),
			primary = base.key_chord(K | u32(base.Key_Code.Key_K), K | u32(base.Key_Code.Key_I)),
			weight  = P2_WEIGHT,
		}},
	}, nil, show_or_focus_hover)
	eb.register_editor_action({
		id       = SHOW_DEFINITION_PREVIEW_HOVER_ACTION_ID,
		label    = "Show Definition Preview Hover",
		metadata = p2_metadata("Show the definition preview hover in the editor."),
	}, nil, show_definition_preview_hover)
	eb.register_editor_action({id = HIDE_HOVER_ACTION_ID, label = "Hide Hover", alias = "Hide Content Hover"}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := content_hover_controller_get(editor); c != nil do content_hover_controller_hide_content_hover(c)
		return nil
	})
	focused := platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HOVER_FOCUSED)
	for &action in scroll_actions {
		alternatives := [1]u32{action.alternative}
		eb.register_editor_action({
			id           = action.id,
			label        = action.label,
			precondition = focused,
			metadata     = p2_metadata(action.description),
			kb_opts      = {{kb_expr = focused, primary = action.key, secondary = alternatives[:1 if action.alternative != 0 else 0], weight = P2_WEIGHT}},
		}, &action, proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
			if c := content_hover_controller_get(editor); c != nil do content_hover_controller_scroll(c, (^Scroll_Action)(data).to)
			return nil
		})
	}
	visible := platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HOVER_VISIBLE)
	eb.register_editor_action({id = INCREASE_HOVER_VERBOSITY_ACTION_ID, label = INCREASE_HOVER_VERBOSITY_ACTION_LABEL, precondition = visible}, &increase, update_verbosity)
	eb.register_editor_action({id = DECREASE_HOVER_VERBOSITY_ACTION_ID, label = DECREASE_HOVER_VERBOSITY_ACTION_LABEL, precondition = visible}, &decrease, update_verbosity)

	register_markdown_hover_participant()
	register_marker_hover_participant()
	_ = platform.commands_registry_register_command(HIDE_LONG_LINE_WARNING_HOVER_ACTION_ID, nil, proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
		if services.configuration != nil do base.promise_release(platform.configuration_service_update_value(services.configuration, "editor.hover.showLongLineWarning", false))
		return nil
	})
	_ = platform.register_theming_participant(nil, proc(_: rawptr, theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector) {
		border, ok := platform.color_theme_get_color(theme, platform.EDITOR_HOVER_BORDER).?
		if !ok do return
		css := base.color_css_format(base.color_transparent(border, 0.5), context.temp_allocator)
		collector.add_rule(collector.data, fmt.tprintf(".monaco-editor .monaco-hover .hover-row:not(:first-child):not(:empty) {{ border-top: 1px solid %s; }}", css))
		collector.add_rule(collector.data, fmt.tprintf(".monaco-editor .monaco-hover hr {{ border-top: 1px solid %s; border-bottom: 0px solid %s; }}", css, css))
	})
	register_hover_accessible_views()
}

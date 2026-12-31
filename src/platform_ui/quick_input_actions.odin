// Ported from vscode/src/vs/platform/quickinput/browser/quickInputActions.ts (MIT)
package platform_ui

import "hc:base"
import "hc:platform"

@(private = "file")
CTRL :: base.KEY_MOD_WIN_CTRL when base.IS_MACINTOSH else base.KEY_MOD_CTRL_CMD

@(private = "file")
Extra_Modifier :: enum u8 {
	Alt,
	Ctrl,
	Cmd, // macOS
	Shift,
}

// The key alone and with all combinations of the modifiers
@(private = "file")
secondary_keys :: proc(primary: u32, first: []u32, extra: bit_set[Extra_Modifier]) -> []u32 { // temp
	out := make([dynamic]u32, context.temp_allocator)
	append(&out, ..first)
	if .Alt in extra do append(&out, base.KEY_MOD_ALT | primary)
	if .Ctrl in extra {
		append(&out, CTRL | primary)
		if .Alt in extra do append(&out, base.KEY_MOD_ALT | CTRL | primary)
	}
	if .Shift in extra {
		append(&out, base.KEY_MOD_SHIFT | primary)
		if .Alt in extra do append(&out, base.KEY_MOD_ALT | base.KEY_MOD_SHIFT | primary)
		if .Ctrl in extra {
			append(&out, CTRL | base.KEY_MOD_SHIFT | primary)
			if .Alt in extra do append(&out, base.KEY_MOD_ALT | CTRL | base.KEY_MOD_SHIFT | primary)
		}
	}
	when base.IS_MACINTOSH {
		if .Cmd in extra {
			CMD :: base.KEY_MOD_CTRL_CMD
			append(&out, CMD | primary)
			if .Ctrl in extra do append(&out, CMD | CTRL | primary)
			if .Alt in extra {
				append(&out, CMD | base.KEY_MOD_ALT | primary)
				if .Ctrl in extra do append(&out, CMD | base.KEY_MOD_ALT | CTRL | primary)
			}
		}
	}
	return out[:]
}

@(private = "file")
QUICK_INPUT_METADATA := platform.Command_Metadata{description = "Used while in the context of any kind of quick input. If you change one keybinding for this command, you should change all of the other keybindings (modifier variants) of this command as well."}
@(private = "file")
QUICK_PICK_METADATA := platform.Command_Metadata{description = "Used while in the context of the quick pick. If you change one keybinding for this command, you should change all of the other keybindings (modifier variants) of this command as well."}
@(private = "file")
ACCEPT_METADATA := platform.Command_Metadata{description = "Used while in the context of some quick input. If you change one keybinding for this command, you should change all of the other keybindings (modifier variants) of this command as well."}
@(private = "file")
NEXT_SEPARATOR_METADATA := platform.Command_Metadata{description = "If we're in quick access mode, this will navigate to the next item. If we are not in quick access mode, this will navigate to the next separator."}
@(private = "file")
PREVIOUS_SEPARATOR_METADATA := platform.Command_Metadata{description = "If we're in quick access mode, this will navigate to the previous item. If we are not in quick access mode, this will navigate to the previous separator."}

@(private = "file")
Focus_Command :: struct {
	focus:          Quick_Pick_Focus,
	quick_navigate: Maybe(Quick_Pick_Focus), // during quick navigation, when a modifier key is down anyway
}

@(private = "file")
FOCUS_PAGE_NEXT := Focus_Command{focus = .Next_Page}
@(private = "file")
FOCUS_PAGE_PREVIOUS := Focus_Command{focus = .Previous_Page}
@(private = "file")
FOCUS_FIRST := Focus_Command{focus = .First}
@(private = "file")
FOCUS_LAST := Focus_Command{focus = .Last}
@(private = "file")
FOCUS_NEXT := Focus_Command{focus = .Next}
@(private = "file")
FOCUS_PREVIOUS := Focus_Command{focus = .Previous}
@(private = "file")
FOCUS_NEXT_SEPARATOR := Focus_Command{focus = .Next_Separator}
@(private = "file")
FOCUS_PREVIOUS_SEPARATOR := Focus_Command{focus = .Previous_Separator}
@(private = "file")
FOCUS_NEXT_SEPARATOR_OR_ITEM := Focus_Command{.Next_Separator, .Next}
@(private = "file")
FOCUS_PREVIOUS_SEPARATOR_OR_ITEM := Focus_Command{.Previous_Separator, .Previous}

@(private = "file")
current_quick_input :: proc(services: ^platform.Services) -> ^Quick_Input {
	s := platform.services_get(services, Quick_Input_Service)
	return s.current if s != nil else nil
}

@(private = "file")
run_focus :: proc(data: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
	command := (^Focus_Command)(data)
	q := current_quick_input(services)
	if q == nil || q.type != .Quick_Pick do return nil
	p := (^Quick_Pick)(q)
	if focus, ok := command.quick_navigate.?; ok && p.quick_navigate != nil do quick_pick_focus(p, focus)
	else do quick_pick_focus(p, command.focus)
	return nil
}

@(private = "file")
run_accept :: proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
	q := current_quick_input(services)
	if q == nil do return nil
	#partial switch q.type {
	case .Quick_Pick: quick_pick_accept((^Quick_Pick)(q))
	case .Input_Box: input_box_accept((^Input_Box)(q))
	}
	return nil
}

// Upstream registers these commands and keybindings when the module loads. Call once at startup.
register_quick_input_actions :: proc() {
	WEIGHT :: int(platform.Keybinding_Weight.Workbench_Contrib)
	is_pick := platform.context_key_expr_equals(QUICK_INPUT_TYPE_CONTEXT.key, "quickPick")
	in_pick := platform.context_key_expr_and(is_pick, in_quick_input_context())

	focus_command :: proc(id: string, primary: u32, command: ^Focus_Command, when_: ^platform.Context_Key_Expression, extra: bit_set[Extra_Modifier] = {}, secondary: []u32 = nil, metadata: ^platform.Command_Metadata = nil) {
		platform.register_command_and_keybinding_rule({
			rule = {id = id, weight = WEIGHT, when_ = when_, primary = primary, secondary = secondary_keys(primary, secondary, extra)},
			data = command,
			handler = run_focus,
			metadata = metadata if metadata != nil else &QUICK_PICK_METADATA,
		})
	}
	ALL :: bit_set[Extra_Modifier]{.Alt, .Ctrl, .Cmd}
	DOWN, UP :: u32(base.Key_Code.Down_Arrow), u32(base.Key_Code.Up_Arrow)
	focus_command("quickInput.pageNext", u32(base.Key_Code.Page_Down), &FOCUS_PAGE_NEXT, in_pick, ALL)
	focus_command("quickInput.pagePrevious", u32(base.Key_Code.Page_Up), &FOCUS_PAGE_PREVIOUS, in_pick, ALL)
	focus_command("quickInput.first", CTRL | u32(base.Key_Code.Home), &FOCUS_FIRST, in_pick, {.Alt, .Cmd})
	focus_command("quickInput.last", CTRL | u32(base.Key_Code.End), &FOCUS_LAST, in_pick, {.Alt, .Cmd})
	focus_command("quickInput.next", DOWN, &FOCUS_NEXT, in_pick, {.Ctrl})
	focus_command("quickInput.previous", UP, &FOCUS_PREVIOUS, in_pick, {.Ctrl})

	// Quick navigation already holds a modifier key down, with which the arrow keys must go to the next item. One more modifier key goes
	// to the next separator there.
	CMD, ALT :: base.KEY_MOD_CTRL_CMD, base.KEY_MOD_ALT
	FALLBACK :: CMD when base.IS_MACINTOSH else ALT
	focus_command("quickInput.nextSeparatorWithQuickAccessFallback", FALLBACK | DOWN, &FOCUS_NEXT_SEPARATOR_OR_ITEM, in_pick, metadata = &NEXT_SEPARATOR_METADATA)
	focus_command("quickInput.previousSeparatorWithQuickAccessFallback", FALLBACK | UP, &FOCUS_PREVIOUS_SEPARATOR_OR_ITEM, in_pick, metadata = &PREVIOUS_SEPARATOR_METADATA)
	when base.IS_MACINTOSH {
		focus_command("quickInput.nextSeparator", CMD | ALT | DOWN, &FOCUS_NEXT_SEPARATOR, in_pick, {.Ctrl}, {CMD | CTRL | DOWN})
		focus_command("quickInput.previousSeparator", CMD | ALT | UP, &FOCUS_PREVIOUS_SEPARATOR, in_pick, {.Ctrl}, {CMD | CTRL | UP})
	} else {
		focus_command("quickInput.nextSeparator", CMD | ALT | DOWN, &FOCUS_NEXT_SEPARATOR, in_pick)
		focus_command("quickInput.previousSeparator", CMD | ALT | UP, &FOCUS_PREVIOUS_SEPARATOR, in_pick)
	}

	enter := u32(base.Key_Code.Enter)
	platform.register_command_and_keybinding_rule({
		rule = {
			id = "quickInput.accept",
			weight = WEIGHT,
			// A widget handles Enter by itself.
			when_ = platform.context_key_expr_and(platform.context_key_expr_not_equals(QUICK_INPUT_TYPE_CONTEXT.key, "quickWidget"), in_quick_input_context()),
			primary = enter,
			secondary = secondary_keys(enter, nil, {.Alt, .Ctrl, .Cmd, .Shift}),
		},
		handler = run_accept,
		metadata = &ACCEPT_METADATA,
	})

	not_in_input := platform.context_key_expr_not(platform.INPUT_FOCUSED_CONTEXT_KEY)
	right := u32(base.Key_Code.Right_Arrow)
	platform.register_command_and_keybinding_rule({
		rule = {
			id = "quickInput.acceptInBackground",
			// More than the default keybinding for Cmd+Alt+Right
			weight = WEIGHT + 50,
			when_ = platform.context_key_expr_and(in_pick, platform.context_key_expr_or(not_in_input, end_of_quick_input_box_context())),
			primary = right,
			secondary = secondary_keys(right, nil, ALL),
		},
		handler = proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			if q := current_quick_input(services); q != nil && q.type == .Quick_Pick do quick_pick_accept((^Quick_Pick)(q), true)
			return nil
		},
		metadata = &QUICK_PICK_METADATA,
	})

	escape := u32(base.Key_Code.Escape)
	platform.register_command_and_keybinding_rule({
		rule = {id = "quickInput.hide", weight = WEIGHT, when_ = in_quick_input_context(), primary = escape, secondary = secondary_keys(escape, nil, ALL)},
		handler = proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			if q := current_quick_input(services); q != nil do quick_input_hide(q)
			return nil
		},
		metadata = &QUICK_INPUT_METADATA,
	})
	platform.register_command_and_keybinding_rule({
		rule = {id = "quickInput.toggleCheckbox", weight = WEIGHT, when_ = platform.context_key_expr_and(in_pick, not_in_input), primary = u32(base.Key_Code.Space)},
		handler = proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			if s := platform.services_get(services, Quick_Input_Service); s != nil do quick_input_service_toggle(s)
			return nil
		},
		metadata = &QUICK_PICK_METADATA,
	})
	platform.register_command_and_keybinding_rule({
		rule = {id = "quickInput.toggleHover", weight = WEIGHT, when_ = in_pick, primary = CTRL | u32(base.Key_Code.Space)},
		handler = proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
			if s := platform.services_get(services, Quick_Input_Service); s != nil do quick_input_service_toggle_hover(s)
			return nil
		},
		metadata = &QUICK_PICK_METADATA,
	})
}

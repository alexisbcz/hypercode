// "@" goes to a symbol of the active editor, "#" to one of the workspace.
// Behaviour follows vscode/src/vs/workbench/contrib/{codeEditor/browser/quickaccess/gotoSymbolQuickAccess,search/browser/symbolsQuickAccess}.ts (MIT).
package wb_language

import "core:mem"
import "core:slice"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import contrib "hc:editor_contrib"
import "hc:editor_lsp"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private = "file")
WORKSPACE_SYMBOL_PREFIX :: "#"
@(private = "file")
GOTO_SYMBOL_COMMAND :: "workbench.action.gotoSymbol"
@(private = "file")
SHOW_ALL_SYMBOLS_COMMAND :: "workbench.action.showAllSymbols"
@(private = "file")
SIDE_DIRECTION_SETTING :: "workbench.editor.openSideBySideDirection"

// The symbols that the language servers of a window know about, for other features such as "Go to File" with symbols. nil before the
// feature exists.
workspace_symbol_registry_of :: proc(w: ^wb.Workbench) -> ^editor_lsp.Workspace_Symbol_Registry {
	s := servers_of(w)
	return &s.symbols if s != nil else nil
}

@(private)
register_symbol_quick_access :: proc() {
	@(static) editor_help := [?]platform_ui.Quick_Access_Help {
		{prefix = contrib.GOTO_SYMBOL_PREFIX, description = "Go to Symbol in Editor", command_id = GOTO_SYMBOL_COMMAND, command_center_order = 40},
		{prefix = contrib.GOTO_SYMBOL_PREFIX_BY_CATEGORY, description = "Go to Symbol in Editor by Category"},
	}
	wb.register_disposable(platform_ui.quick_access_register_provider({
		prefix = contrib.GOTO_SYMBOL_PREFIX, placeholder = "Type the name of a symbol to go to.", help_entries = editor_help[:], context_key = "inFileSymbolsPicker",
		create = goto_symbol_create,
	}))
	@(static) workspace_help := [?]platform_ui.Quick_Access_Help{{description = "Go to Symbol in Workspace", command_id = SHOW_ALL_SYMBOLS_COMMAND}}
	wb.register_disposable(platform_ui.quick_access_register_provider({
		prefix = WORKSPACE_SYMBOL_PREFIX, placeholder = "Type the name of a symbol to open.", help_entries = workspace_help[:], context_key = "inWorkspaceSymbolsPicker",
		create = proc(services: ^platform.Services) -> platform_ui.Quick_Access_Provider {
			p := wb.sh_new(Workspace_Symbols)
			p.window = wb.workbench_of(services).id
			p.prefix = WORKSPACE_SYMBOL_PREFIX
			p.options.can_accept_in_background = true
			p.options.no_results_pick = proc(p: ^platform_ui.Picker_Quick_Access_Provider, filter: string) -> platform_ui.Picks {
				return message_picks("No matching workspace symbols" if filter != "" else "Type to search for symbols in the workspace")
			}
			p.get_picks = workspace_picks
			return platform_ui.picker_quick_access_provider(p, proc(data: rawptr) {free(data, heap())})
		},
	}))

	has_symbols := platform.context_key_expr_has(ec.EDITOR_CONTEXT_HAS_DOCUMENT_SYMBOL_PROVIDER.key)
	go := platform.MENU_MENUBAR_GO_MENU
	command(GOTO_SYMBOL_COMMAND, "Go to Symbol in Editor...", "", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		wb.quick_access_open(w, contrib.GOTO_SYMBOL_PREFIX)
		return nil
	}, {
		mnemonic = "Go to &&Symbol in Editor...", when_ = has_symbols, keys = {primary = CMD | SHIFT | code(.Key_O)},
		menus = {{id = go, group = "4_symbol_nav", order = 1}},
	})
	command(SHOW_ALL_SYMBOLS_COMMAND, "Go to Symbol in Workspace...", "", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> Value_Promise {
		wb.quick_access_open(w, strings.concatenate({WORKSPACE_SYMBOL_PREFIX, wb.sh_arg_string(args, 0)}, context.temp_allocator))
		return nil
	}, {mnemonic = "Go to Symbol in &&Workspace...", keys = {primary = CMD | code(.Key_T)}, menus = {{id = go, group = "3_global_nav", order = 2}}})
}

// ---- "@"

@(private = "file")
Goto_Symbol :: struct {
	using goto_symbol: contrib.Goto_Symbol_Quick_Access, // first field
	w:                 ^wb.Workbench,
}

@(private = "file")
goto_symbol_create :: proc(services: ^platform.Services) -> platform_ui.Quick_Access_Provider {
	p := wb.sh_new(Goto_Symbol)
	p.w = wb.workbench_of(services)
	p.services = services
	p.can_accept_in_background = true
	p.get_active_text_editor_control = proc(p: ^contrib.Editor_Navigation_Quick_Access) -> ^eb.Code_Editor {
		w := (cast(^Goto_Symbol)p).w
		return w.editors.active_code_editor(w.editors.data) if w.editors.active_code_editor != nil else nil
	}
	p.on_did_active_editor_change = &p.w.editors.on_did_active_editor_change
	p.goto_location = proc(p: ^contrib.Editor_Navigation_Quick_Access, ctx: ^contrib.Quick_Access_Text_Editor_Context, options: contrib.Goto_Location_Options) {
		// With a modifier in an editor to the side, else in the same one
		if (options.key_mods.ctrl_cmd || options.force_side_by_side) && ctx.editor != nil {
			if model := eb.code_editor_get_model(ctx.editor); model != nil {
				contrib.quick_access_context_restore_view_state(ctx)
				open_at((cast(^Goto_Symbol)p).w, model.uri, options.range, {pinned = true, preserve_focus = options.preserve_focus, to_side = true})
				return
			}
		}
		contrib.editor_navigation_quick_access_goto_location(ctx, options)
	}
	p.open_side_by_side_direction = proc(p: ^contrib.Goto_Symbol_Quick_Access) -> contrib.Side_By_Side_Direction {
		return .Down if wb.sh_string((cast(^Goto_Symbol)p).w, SIDE_DIRECTION_SETTING, "right") == "down" else .Right
	}
	p.dispose = proc(p: ^contrib.Editor_Navigation_Quick_Access) {free(cast(^Goto_Symbol)p, heap())}
	contrib.goto_symbol_quick_access_init(&p.goto_symbol)
	return contrib.editor_navigation_quick_access_provider(&p.navigation)
}

// ---- "#"

@(private = "file")
Workspace_Symbols :: struct {
	using picker: platform_ui.Picker_Quick_Access_Provider, // first field
	window:       int,
}

@(private = "file")
Symbol_Pick :: struct {
	using entry: platform_ui.Quick_Access_Item, // first field
	window:      int,
	symbol:      editor_lsp.Workspace_Symbol_Item, // lives as long as `results` of the arena
	score:       int,
}

// The items of one answer, with the symbols that they point to.
@(private = "file")
Picks_Arena :: struct {
	arena:   mem.Dynamic_Arena,
	list:    [dynamic]^platform_ui.Quick_Pick_Item,
	results: ^base.Promise([]editor_lsp.Workspace_Symbol_Item), // a reference
	refs:    int, // the picker, and symbols that are being resolved
}

@(private = "file")
arena_create :: proc() -> ^Picks_Arena {
	a := wb.sh_new(Picks_Arena)
	a.refs = 1
	mem.dynamic_arena_init(&a.arena, heap(), heap())
	a.list.allocator = mem.dynamic_arena_allocator(&a.arena)
	return a
}

@(private = "file")
arena_release :: proc(a: ^Picks_Arena) {
	a.refs -= 1
	if a.refs > 0 do return
	if a.results != nil do base.promise_release(a.results)
	mem.dynamic_arena_destroy(&a.arena)
	free(a, heap())
}

@(private = "file")
arena_picks :: proc(a: ^Picks_Arena) -> platform_ui.Picks {
	return {items = a.list[:], data = a, drop = proc(data: rawptr, _: []^platform_ui.Quick_Pick_Item) {arena_release(cast(^Picks_Arena)data)}}
}

@(private = "file")
message_picks :: proc(message: string) -> platform_ui.Picks {
	a := arena_create()
	allocator := mem.dynamic_arena_allocator(&a.arena)
	item := new(platform_ui.Quick_Access_Item, allocator)
	item.label = base.string_to_utf16(message, allocator)
	append(&a.list, cast(^platform_ui.Quick_Pick_Item)item)
	return arena_picks(a)
}

// A search that waits for the typing to pause, then for the servers.
@(private = "file")
Search :: struct {
	window:   int,
	filter:   string, // owned
	token:    base.Cancellation_Token, // a reference
	out:      ^base.Promise(platform_ui.Picks_Answer), // a reference
}

@(private = "file")
workspace_picks :: proc(
	provider: ^platform_ui.Picker_Quick_Access_Provider, filter: string, store: ^base.Disposable_Store, token: base.Cancellation_Token,
	options: ^platform_ui.Quick_Access_Run_Options,
) -> platform_ui.Picks_Result {
	p := cast(^Workspace_Symbols)provider
	s := wb.sh_new(Search)
	s^ = {p.window, wb.sh_clone(strings.trim_space(filter)), base.cancellation_token_retain(token), base.promise_create(platform_ui.Picks_Answer)}
	out := base.promise_retain(s.out)
	base.set_timeout(200, s, proc(data: rawptr) {search_start(cast(^Search)data)})
	return out
}

@(private = "file")
search_end :: proc(s: ^Search, picks: platform_ui.Picks) {
	base.promise_resolve(s.out, platform_ui.Picks_Answer(picks))
	base.promise_release(s.out)
	base.cancellation_token_release(s.token)
	wb.sh_drop(s.filter)
	free(s, heap())
}

@(private = "file")
search_start :: proc(s: ^Search) {
	w := wb.application_get_window(s.window)
	registry := workspace_symbol_registry_of(w) if w != nil && !w.closing else nil
	if registry == nil || base.cancellation_token_is_cancellation_requested(s.token) {
		search_end(s, {})
		return
	}
	// The servers get the words as they were typed; they are matched here as well
	p := editor_lsp.get_workspace_symbols(registry, s.filter, s.token)
	defer base.promise_release(p)
	Waiting :: struct {
		s: ^Search,
		p: ^base.Promise([]editor_lsp.Workspace_Symbol_Item), // a reference
	}
	waiting := wb.sh_new(Waiting)
	waiting^ = {s, base.promise_retain(p)}
	_ = wb.sh_then(p, waiting, proc(data: rawptr, items: []editor_lsp.Workspace_Symbol_Item, err: base.Error) {
		waiting := cast(^Waiting)data
		s := waiting.s
		w := wb.application_get_window(s.window)
		if err != nil || w == nil || base.cancellation_token_is_cancellation_requested(s.token) do search_end(s, {})
		else do search_end(s, symbol_picks(w, s.filter, items, waiting.p))
	}, proc(data: rawptr) {
		waiting := cast(^Waiting)data
		base.promise_release(waiting.p)
		free(waiting, heap())
	})
}

@(private = "file")
symbol_picks :: proc(w: ^wb.Workbench, filter: string, symbols: []editor_lsp.Workspace_Symbol_Item, results: ^base.Promise([]editor_lsp.Workspace_Symbol_Item)) -> platform_ui.Picks {
	a := arena_create()
	a.results = base.promise_retain(results)
	allocator := mem.dynamic_arena_allocator(&a.arena)
	query := base.prepare_query(base.string_to_utf16(filter, context.temp_allocator), context.temp_allocator)
	picks := make([dynamic]^Symbol_Pick, context.temp_allocator)
	for item in symbols {
		label := base.string_to_utf16(item.symbol.name, allocator)
		score: base.Fuzzy_Score2
		if filter != "" {
			ok: bool
			score, ok = base.score_fuzzy2(label, &query, allocator = allocator)
			if !ok do continue
		}
		pick := new(Symbol_Pick, allocator)
		pick.window, pick.symbol, pick.score = w.id, item, score.score
		pick.label = label
		pick.ignore_icons = true
		pick.icon_class = base.theme_icon_as_class_name(ec.symbol_kind_to_icon(item.symbol.kind), allocator)
		pick.highlights.label = score.matches
		pick.strikethrough = .Deprecated in item.symbol.tags
		place := relative_label(w, item.symbol.uri)
		if item.symbol.container_name != "" do place = strings.concatenate({item.symbol.container_name, " • ", place}, context.temp_allocator)
		pick.description = base.string_to_utf16(place, allocator)
		pick.aria_label = strings.concatenate({item.symbol.name, ", ", ec.symbol_kind_name(item.symbol.kind)}, allocator)
		pick.resource = item.symbol.uri
		pick.data = a
		pick.accept = proc(item: ^platform_ui.Quick_Access_Item, key_mods: platform_ui.Key_Mods, e: platform_ui.Quick_Pick_Accept_Event) {
			open_symbol(cast(^Symbol_Pick)item, {to_side = key_mods.ctrl_cmd, pinned = !e.in_background, preserve_focus = e.in_background})
		}
		append(&picks, pick)
	}
	// Stable: symbols that match equally well stay in the order of the servers
	slice.stable_sort_by(picks[:], proc(a, b: ^Symbol_Pick) -> bool {return a.score > b.score})
	for pick in picks do append(&a.list, cast(^platform_ui.Quick_Pick_Item)pick)
	return arena_picks(a)
}

@(private = "file")
open_symbol :: proc(pick: ^Symbol_Pick, how: Reveal) {
	w := wb.application_get_window(pick.window)
	if w == nil do return
	provider := pick.symbol.provider
	if pick.symbol.symbol.range != nil || provider == nil || provider.resolve_workspace_symbol == nil {
		open_at(w, pick.symbol.symbol.uri, pick.symbol.symbol.range, how)
		return
	}
	// The server left out where exactly it is
	p := provider.resolve_workspace_symbol(provider.data, &pick.symbol.symbol, nil)
	if p == nil {
		open_at(w, pick.symbol.symbol.uri, nil, how)
		return
	}
	defer base.promise_release(p)
	Resolving :: struct {
		pick: ^Symbol_Pick,
		how:  Reveal,
	}
	r := wb.sh_new(Resolving)
	r^ = {pick, how}
	(cast(^Picks_Arena)pick.data).refs += 1
	_ = wb.sh_then(p, r, proc(data: rawptr, resolved: Maybe(editor_lsp.Workspace_Symbol), _: base.Error) {
		r := cast(^Resolving)data
		w := wb.application_get_window(r.pick.window)
		if w == nil || w.closing do return
		if symbol, ok := resolved.?; ok do open_at(w, symbol.uri, symbol.range, r.how)
		else do open_at(w, r.pick.symbol.symbol.uri, nil, r.how)
	}, proc(data: rawptr) {
		r := cast(^Resolving)data
		arena_release(cast(^Picks_Arena)r.pick.data)
		free(r, heap())
	})
}

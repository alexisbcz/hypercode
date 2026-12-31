// Ported from vscode/src/vs/editor/contrib/quickAccess/browser/gotoSymbolQuickAccess.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

GOTO_SYMBOL_PREFIX :: "@"
GOTO_SYMBOL_SCOPE_PREFIX :: ":"
GOTO_SYMBOL_PREFIX_BY_CATEGORY :: GOTO_SYMBOL_PREFIX + GOTO_SYMBOL_SCOPE_PREFIX

// An item of the picker for a symbol. Items without a range are messages.
Goto_Symbol_Item :: struct {
	using item:  pui.Quick_Pick_Item, // first field
	kind:        ec.Symbol_Kind,
	index:       int,
	score:       Maybe(int),
	uri:         base.Uri,
	symbol_name: string,
	range:       Maybe(Goto_Symbol_Range),
	attach:      proc(item: ^Goto_Symbol_Item, key_mods: pui.Key_Mods, event: pui.Quick_Pick_Accept_Event), // optional: runs instead with the shift key
}

Goto_Symbol_Range :: struct {
	decoration: ec.Range,
	selection:  ec.Range,
}

Side_By_Side_Direction :: enum u8 {
	None,
	Right,
	Down,
}

// The symbols of a document, flat. Reference counted.
Goto_Symbol_List :: struct {
	refs:    int,
	model:   ^Outline_Model, // has the texts; nil when the request was cancelled
	symbols: []ec.Document_Symbol, // owned slice
}

goto_symbol_list_retain :: proc(l: ^Goto_Symbol_List) -> ^Goto_Symbol_List {
	l.refs += 1
	return l
}

goto_symbol_list_release :: proc(l: ^Goto_Symbol_List) {
	if l == nil do return
	l.refs -= 1
	if l.refs > 0 do return
	delete(l.symbols, lf_heap())
	if l.model != nil do outline_model_release(l.model)
	free(l, lf_heap())
}

// Goes to a symbol of the document. The owner sets `services` and the editor access, then calls goto_symbol_quick_access_init. Make
// the provider with editor_navigation_quick_access_provider.
Goto_Symbol_Quick_Access :: struct {
	using navigation:            Editor_Navigation_Quick_Access, // first field
	// Optional: with a direction, items have a button that opens them there
	open_side_by_side_direction: proc(p: ^Goto_Symbol_Quick_Access) -> Side_By_Side_Direction,
	// Optional: completes an item, whose texts live in `allocator`. For `attach`.
	complete_item:               proc(p: ^Goto_Symbol_Quick_Access, item: ^Goto_Symbol_Item),
}

goto_symbol_quick_access_init :: proc(p: ^Goto_Symbol_Quick_Access) {
	p.can_accept_in_background = true
	p.provide_with_text_editor = provide_with_text_editor
	p.provide_without_text_editor = proc(_: ^Editor_Navigation_Quick_Access, picker: ^pui.Quick_Pick, _: base.Cancellation_Token) -> base.Disposable {
		provide_label_pick(picker, "To go to a symbol, first open a text editor with symbol information.")
		return {}
	}
}

// `label` is static.
@(private = "file")
provide_label_pick :: proc(picker: ^pui.Quick_Pick, label: string) {
	picker.aria_label = label
	item := new(Goto_Symbol_Item, lf_heap())
	item.label = base.string_to_utf16(label, lf_heap())
	item.kind = .String
	pui.quick_pick_set_items(picker, {item}, nil, proc(_: rawptr, items: []^pui.Quick_Pick_Item) {
		for item in items {
			lf_delete16(item.label)
			free(item, lf_heap())
		}
	})
}

@(private = "file")
Symbol_Session :: struct {
	refs:                int, // the provider and pending work
	is_disposed:         bool,
	p:                   ^Goto_Symbol_Quick_Access,
	ctx:                 ^Quick_Access_Text_Editor_Context,
	picker:              ^pui.Quick_Pick,
	token:               base.Cancellation_Token, // retained
	options:             ^pui.Quick_Access_Run_Options, // or nil
	model:               ^ec.Text_Model, // nil once it is disposed
	registry_listener:   base.Disposable,
	list:                ^Goto_Symbol_List, // nil until it is there
	is_loading:          bool,
	position_to_enclose: Maybe(ec.Position), // for the first picks
	store:               base.Disposable_Store,
}

@(private = "file")
session_release :: proc(data: rawptr) {
	s := cast(^Symbol_Session)data
	s.refs -= 1
	if s.refs > 0 do return
	goto_symbol_list_release(s.list)
	base.cancellation_token_release(s.token)
	lf_free_later(s)
}

@(private = "file")
provide_with_text_editor :: proc(p: ^Editor_Navigation_Quick_Access, ctx: ^Quick_Access_Text_Editor_Context, picker: ^pui.Quick_Pick, token: base.Cancellation_Token, options: ^pui.Quick_Access_Run_Options) -> base.Disposable {
	model := eb.code_editor_get_model(ctx.editor)
	if model == nil do return {}
	s := new(Symbol_Session, lf_heap())
	s^ = {refs = 1, p = cast(^Goto_Symbol_Quick_Access)p, ctx = ctx, picker = picker, token = base.cancellation_token_retain(token), options = options, model = model}
	s.store.items.allocator = lf_heap()
	base.store_add(&s.store, base.subscribe(&model.on_will_dispose, s, proc(data: rawptr, _: struct{}) {(cast(^Symbol_Session)data).model = nil}))

	registry := &lf_features(p.services).document_symbol_provider
	if ec.language_feature_registry_has(registry, model) {
		// Provide symbols from model if available in registry
		provide_with_editor_symbols(s)
	} else {
		// Otherwise show an entry for a model without registry. But give a chance to resolve the symbols at a later point if possible:
		// the picker may be opened very early after the model has loaded but before the language registry is ready.
		// https://github.com/microsoft/vscode/issues/70607
		provide_label_pick(picker, "The active text editor does not provide symbol information.")
		s.registry_listener = base.subscribe(&registry.on_did_change, s, proc(data: rawptr, _: int) {
			s := cast(^Symbol_Session)data
			if s.model == nil || s.ctx.editor == nil || base.cancellation_token_is_cancellation_requested(s.token) do return
			if !ec.language_feature_registry_has(&lf_features(s.p.services).document_symbol_provider, s.model) do return
			base.dispose(&s.registry_listener)
			s.options = nil
			provide_with_editor_symbols(s)
		})
	}
	return base.to_disposable(s, proc(data: rawptr) {
		s := cast(^Symbol_Session)data
		s.is_disposed = true
		base.dispose(&s.registry_listener)
		base.store_destroy(&s.store)
		session_release(s)
	})
}

@(private = "file")
provide_with_editor_symbols :: proc(s: ^Symbol_Session) {
	// Goto symbol once picked
	base.store_add(&s.store, base.subscribe(&s.picker.on_did_accept, s, proc(data: rawptr, event: pui.Quick_Pick_Accept_Event) {
		s := cast(^Symbol_Session)data
		if len(s.picker.selected_items) == 0 do return
		item := cast(^Goto_Symbol_Item)s.picker.selected_items[0]
		range, ok := item.range.?
		if !ok do return
		key_mods := pui.quick_pick_key_mods(s.picker)
		// When shift is held and attach is available, delegate to attach instead of navigating
		if key_mods.shift && item.attach != nil {
			item.attach(item, key_mods, event)
			return
		}
		picker, options := s.picker, s.options
		s.refs += 1
		defer session_release(s)
		navigation_goto(s.ctx, {range = range.selection, key_mods = key_mods, preserve_focus = event.in_background})
		if s.is_disposed do return // Going there has closed the picker.
		if options != nil && options.handle_accept != nil do options.handle_accept(options.data, item, event.in_background)
		if !event.in_background && !s.is_disposed do pui.quick_input_hide(picker)
	}))

	// Goto symbol side by side if enabled
	base.store_add(&s.store, base.subscribe(&s.picker.on_did_trigger_item_button, s, proc(data: rawptr, event: pui.Quick_Pick_Item_Button_Event) {
		s := cast(^Symbol_Session)data
		if event.item == nil do return
		range, ok := (cast(^Goto_Symbol_Item)event.item).range.?
		if !ok do return
		picker := s.picker
		s.refs += 1
		defer session_release(s)
		navigation_goto(s.ctx, {range = range.selection, key_mods = pui.quick_pick_key_mods(picker), force_side_by_side = true})
		if !s.is_disposed do pui.quick_input_hide(picker)
	}))

	// Set initial picks and update on type
	base.store_add(&s.store, base.subscribe(&s.picker.on_did_change_value, s, proc(data: rawptr, _: string) {
		s := cast(^Symbol_Session)data
		s.position_to_enclose = nil
		update(s)
	}))

	// Reveal and decorate when active item changes
	base.store_add(&s.store, base.subscribe(&s.picker.on_did_change_active, s, proc(data: rawptr, items: []^pui.Quick_Pick_Item) {
		s := cast(^Symbol_Session)data
		if len(items) == 0 || s.ctx.editor == nil do return
		range, ok := (cast(^Goto_Symbol_Item)items[0]).range.?
		if !ok do return
		eb.code_editor_reveal_range_in_center(s.ctx.editor, range.selection, .Smooth)
		editor_navigation_quick_access_add_decorations(s.ctx, range.decoration)
	}))
	if selection, ok := eb.code_editor_get_selection(s.ctx.editor).?; ok do s.position_to_enclose = ec.selection_get_position(selection)

	// Resolve symbols from document once and reuse this request for all filtering and typing then on
	s.is_loading = true
	set_busy(s, true)
	s.refs += 1
	symbols := goto_symbol_quick_access_get_document_symbols(s.p.services, s.model, s.token)
	base.promise_then(symbols, s, proc(data: rawptr, list: ^Goto_Symbol_List, err: base.Error) {
		s := cast(^Symbol_Session)data
		defer session_release(s)
		s.is_loading = false
		if err != nil && !base.is_cancellation_error(err) do base.on_unexpected_error(err)
		if s.is_disposed || base.cancellation_token_is_cancellation_requested(s.token) do return
		set_busy(s, false)
		if err != nil do return
		s.list = goto_symbol_list_retain(list)
		update(s)
	}, session_release)
	base.promise_release(symbols)
}

@(private = "file")
set_busy :: proc(s: ^Symbol_Session, busy: bool) {
	if s.picker.busy == busy do return
	s.picker.busy = busy
	pui.quick_input_update(s.picker)
}

@(private = "file")
update :: proc(s: ^Symbol_Session) {
	if s.list == nil do return // Loading them calls this again.
	value := s.picker.value
	text := base.text_trim(value[min(len(GOTO_SYMBOL_PREFIX), len(value)):])
	query := base.prepare_query(lf_utf16(text), context.temp_allocator)
	direction := s.p.open_side_by_side_direction(s.p) if s.p.open_side_by_side_direction != nil else .None
	uri := s.list.model.uri if s.list.model != nil else base.Uri{}
	picks := goto_symbol_quick_access_get_symbol_picks(s.list.symbols, &query, uri, direction)
	if len(picks.items) == 0 {
		picks.drop(picks.data, picks.items)
		provide_label_pick(s.picker, "No matching editor symbols" if len(query.original) > 0 else "No editor symbols")
		return
	}
	if s.p.complete_item != nil do for item in picks.items do if item.type != .Separator do s.p.complete_item(s.p, cast(^Goto_Symbol_Item)item)
	pui.quick_pick_set_items(s.picker, picks.items, picks.data, picks.drop)

	position, ok := s.position_to_enclose.?
	if !ok || len(query.original) > 0 do return
	#reverse for item in pui.quick_pick_items(s.picker) {
		if item.type == .Separator do continue
		range := (cast(^Goto_Symbol_Item)item).range.? or_continue
		if !ec.range_contains_position(range.decoration, position) do continue
		pui.quick_pick_set_active_items(s.picker, {item})
		break
	}
}

@(private = "file")
right_button := pui.Quick_Input_Button{icon_class = "codicon codicon-split-horizontal", tooltip = "Open to the Side"}
@(private = "file")
down_button := pui.Quick_Input_Button{icon_class = "codicon codicon-split-vertical", tooltip = "Open to the Bottom"}

// The picks for a query, which starts with ":" to group them by kind; `extra_container_label` goes in front of the containers.
// The items are Goto_Symbol_Item, also the separators; the slice lives as long as they do: until the caller calls `drop`.
goto_symbol_quick_access_get_symbol_picks :: proc(
	symbols: []ec.Document_Symbol,
	query: ^base.Prepared_Query,
	uri: base.Uri,
	direction := Side_By_Side_Direction.None,
	extra_container_label := "",
) -> (
	picks: pui.Picks,
) {
	arena := new(virtual.Arena, lf_heap())
	_ = virtual.arena_init_growing(arena)
	allocator := virtual.arena_allocator(arena)
	picks.data = arena
	picks.drop = proc(data: rawptr, _: []^pui.Quick_Pick_Item) {
		virtual.arena_destroy(cast(^virtual.Arena)data)
		free(data, lf_heap())
	}

	filter_by_symbol_kind := len(query.original) > 0 && query.original[0] == ':'
	filter_pos := 1 if filter_by_symbol_kind else 0

	// Split between symbol and container query
	has_container_query := len(query.values) > 1
	symbol_query, container_query: base.Prepared_Query
	if has_container_query {
		symbol_query = base.piece_to_query(query.values[0], context.temp_allocator) // symbol: only match on first part
		container_query = base.piece_to_query(query.values[1:], context.temp_allocator) // container: match on all but first parts
	} else {
		symbol_query = query^
	}

	buttons: []^pui.Quick_Input_Button
	if direction != .None {
		buttons = make([]^pui.Quick_Input_Button, 1, allocator)
		buttons[0] = &right_button if direction == .Right else &down_button
	}
	item_uri := base.uri_clone(uri, allocator)

	// Convert to symbol picks and apply filtering
	filtered := make([dynamic]^Goto_Symbol_Item, context.temp_allocator)
	for symbol, index in symbols {
		symbol_label := base.text_trim(symbol.name)
		icon := fmt.tprintf("$(%s) ", ec.symbol_kind_to_icon(symbol.kind).id)
		label := base.string_to_utf16(fmt.tprintf("%s%s", icon, symbol_label), allocator)
		icon_offset := len(icon) // it is ASCII

		container := symbol.container_name
		if extra_container_label != "" {
			container = fmt.tprintf("%s • %s", extra_container_label, container) if container != "" else extra_container_label
		}
		container_label := base.string_to_utf16(container, allocator)

		score: Maybe(int)
		symbol_matches, container_matches: []base.Match
		if len(query.original) > filter_pos {
			// First: try to score on the entire query, it is possible that the symbol matches perfectly (e.g. searching for "change
			// log" can be a match on a markdown symbol "change log"). In that case we want to skip the container query altogether.
			skip_container_query := false
			if has_container_query {
				if result, ok := base.score_fuzzy2(label, &query.piece, filter_pos, icon_offset, allocator); ok {
					score, symbol_matches = result.score, result.matches
					skip_container_query = true // since we consumed the query, skip any container matching
				}
			}

			// Otherwise: score on the symbol query and match on the container later
			if score == nil {
				result := base.score_fuzzy2(label, &symbol_query, filter_pos, icon_offset, allocator) or_continue
				score, symbol_matches = result.score, result.matches
			}

			// Score by container if specified
			if !skip_container_query && has_container_query {
				if container == "" || len(container_query.original) == 0 do continue
				result := base.score_fuzzy2(container_label, &container_query, allocator = allocator) or_continue
				container_matches = result.matches
				score = score.? + result.score // boost symbolScore by containerScore
			}
		}

		deprecated := ec.Symbol_Tag.Deprecated in symbol.tags
		item := new(Goto_Symbol_Item, allocator)
		item.index, item.kind, item.score = index, symbol.kind, score
		item.label = label
		item.aria_label = ec.get_aria_label_for_symbol(symbol.name, symbol.kind, allocator)
		item.description = container_label
		if !deprecated do item.highlights = {label = symbol_matches, description = container_matches}
		item.range = Goto_Symbol_Range {
			selection  = ec.range_collapse_to_start(symbol.selection_range),
			decoration = symbol.range,
		}
		item.uri = item_uri
		item.symbol_name = strings.clone(symbol_label, allocator)
		item.strikethrough = deprecated
		item.buttons = buttons
		append(&filtered, item)
	}
	if len(filtered) == 0 do return

	// Sort by score
	by_score :: proc(a, b: ^Goto_Symbol_Item) -> bool {
		score_a, has_a := a.score.?
		score_b, has_b := b.score.?
		if has_a != has_b do return has_a
		if score_a != score_b do return score_a > score_b
		return a.index < b.index
	}
	if filter_by_symbol_kind {
		slice.stable_sort_by(filtered[:], proc(a, b: ^Goto_Symbol_Item) -> bool {
			kind_a, kind_b := kind_label(a.kind), kind_label(b.kind)
			if kind_a != kind_b do return kind_a < kind_b // sort by type first if scoped search
			return by_score(a, b)
		})
	} else {
		slice.stable_sort_by(filtered[:], by_score)
	}

	// Add separator for types
	// - @  only total number of symbols
	// - @: grouped by symbol kind
	out := make([dynamic]^pui.Quick_Pick_Item, 0, len(filtered) + 1, allocator)
	separate :: proc(out: ^[dynamic]^pui.Quick_Pick_Item, label: string, count: int) {
		separator := new(Goto_Symbol_Item, out.allocator)
		separator.type = .Separator
		separator.label = base.string_to_utf16(fmt.tprintf("%s (%d)", label, count), out.allocator)
		append(out, separator)
	}
	if !filter_by_symbol_kind {
		separate(&out, "symbols", len(filtered))
		for item in filtered do append(&out, item)
	} else {
		for start := 0; start < len(filtered); {
			end := start + 1
			for end < len(filtered) && filtered[end].kind == filtered[start].kind do end += 1
			separate(&out, kind_label(filtered[start].kind), end - start)
			for item in filtered[start:end] do append(&out, item)
			start = end
		}
	}
	picks.items = out[:]
	return
}

// The symbols of a document; none when the token is cancelled. The caller owns the promise.
goto_symbol_quick_access_get_document_symbols :: proc(services: ^platform.Services, document: ^ec.Text_Model, token: base.Cancellation_Token) -> ^base.Promise(^Goto_Symbol_List) {
	Request :: struct {
		token: base.Cancellation_Token,
		out:   ^base.Promise(^Goto_Symbol_List),
	}
	r := new_clone(Request{base.cancellation_token_retain(token), base.promise_create(^Goto_Symbol_List, goto_symbol_list_release)}, lf_heap())
	out := base.promise_retain(r.out)
	drop :: proc(data: rawptr) {
		r := cast(^Request)data
		base.cancellation_token_release(r.token)
		base.promise_release(r.out)
		free(r, lf_heap())
	}
	outline := outline_model_service_get_or_create(outline_model_service_get(services), document, token)
	base.promise_then(outline, r, proc(data: rawptr, model: ^Outline_Model, err: base.Error) {
		r := cast(^Request)data
		defer drop(r)
		if err != nil {
			base.promise_reject(r.out, err)
			return
		}
		list := new(Goto_Symbol_List, lf_heap())
		list.refs = 1
		if model != nil && !base.cancellation_token_is_cancellation_requested(r.token) {
			list.model = outline_model_retain(model)
			list.symbols = outline_model_as_list_of_document_symbols(model, lf_heap())
		}
		base.promise_resolve(r.out, list)
	}, drop)
	base.promise_release(outline)
	return out
}

// The label of a group of symbols, without their number.
@(private = "file")
kind_label :: proc(kind: ec.Symbol_Kind) -> string {
	switch kind {
	case .Method: return "methods"
	case .Function: return "functions"
	case .Constructor: return "constructors"
	case .Variable: return "variables"
	case .Class: return "classes"
	case .Struct: return "structs"
	case .Event: return "events"
	case .Operator: return "operators"
	case .Interface: return "interfaces"
	case .Namespace: return "namespaces"
	case .Package: return "packages"
	case .Type_Parameter: return "type parameters"
	case .Module: return "modules"
	case .Property, .Null: return "properties"
	case .Enum: return "enumerations"
	case .Enum_Member: return "enumeration members"
	case .String: return "strings"
	case .File: return "files"
	case .Array: return "arrays"
	case .Number: return "numbers"
	case .Boolean: return "booleans"
	case .Object: return "objects"
	case .Key: return "keys"
	case .Field: return "fields"
	case .Constant: return "constants"
	}
	return "properties"
}

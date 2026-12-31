// Ported from vscode/src/vs/platform/quickinput/browser/commandsQuickAccess.ts (MIT)
// The command palette, without the commands: the user of the provider says which there are.
package platform_ui

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"

COMMANDS_QUICK_ACCESS_PREFIX :: ">"

@(private = "file")
TF_IDF_THRESHOLD :: 0.5
@(private = "file")
TF_IDF_MAX_RESULTS :: 5

// The provider sets aria_label, detail, keybinding, highlights, `accept` and the id by itself.
Command_Quick_Pick :: struct {
	using access:        Quick_Access_Item, // first field
	command_id:          string,
	command_alias:       string,
	command_description: platform.Localized_String,
	command_category:    string,
	args:                []any, // borrowed as long as the item

	// Set by the provider
	provider:            ^Commands_Quick_Access_Provider,
	tf_idf_score:        f64, // 0 = none
	last_use:            int, // counter of the history; 0 = never
	own_trigger:         proc(item: ^Quick_Access_Item, button_index: int, key_mods: Key_Mods) -> Trigger_Result,
	own_buttons:         int,
}

// Embed it as the first field, set `get_command_picks` and pass it to commands_quick_access_provider. `data` of the picks in the
// callbacks is the usual one: whoever gets them calls `drop`.
Commands_Quick_Access_Provider :: struct {
	using picker:                 Picker_Quick_Access_Provider, // first field
	services:                     ^platform.Services,
	history:                      ^Commands_History, // of the quick input service
	show_alias:                   bool,
	suggested_command_ids:        []string, // "commonly used"; borrowed
	// All commands, as Command_Quick_Pick.
	get_command_picks:            proc(p: ^Commands_Quick_Access_Provider, token: base.Cancellation_Token) -> ^base.Promise(Picks),
	// Optional; says whether there is something to add to `picks_so_far`.
	has_additional_command_picks: proc(p: ^Commands_Quick_Access_Provider, filter: string, token: base.Cancellation_Token) -> bool,
	// Commands and separators to add. The slices are borrowed for the call; the items live as long as their results are shown.
	get_additional_command_picks: proc(p: ^Commands_Quick_Access_Provider, all_picks, picks_so_far: []^Quick_Pick_Item, filter: string, token: base.Cancellation_Token) -> ^base.Promise(Picks),
	tf_idf:                       Tf_Idf_Calculator,
}

commands_quick_access_provider_init :: proc(p: ^Commands_Quick_Access_Provider, services: ^platform.Services) {
	p.services = services
	p.prefix = COMMANDS_QUICK_ACCESS_PREFIX
	p.picker.get_picks = get_picks
	p.history = quick_input_service_commands_history(platform.services_get(services, Quick_Input_Service))
	tf_idf_init(&p.tf_idf)
}

commands_quick_access_provider_deinit :: proc(p: ^Commands_Quick_Access_Provider) {tf_idf_destroy(&p.tf_idf)}

// One request for picks
@(private = "file")
Commands_Request :: struct {
	provider: ^Commands_Quick_Access_Provider,
	token:    base.Cancellation_Token, // retained
	filter:   string, // owned
	result:   ^base.Promise(Picks_Answer),
}

// The items that are shown are copies: they live in the arena, next to the picks they come from.
@(private = "file")
Commands_Answer :: struct {
	arena:  mem.Dynamic_Arena,
	source: ^Quick_Item_Set,
}

@(private = "file")
answer_create :: proc(source: Picks) -> ^Commands_Answer {
	a := make_new(Commands_Answer)
	mem.dynamic_arena_init(&a.arena, heap(), heap())
	a.source = quick_item_set_create(source.items, source.data, source.drop)
	return a
}

@(private = "file")
answer_drop :: proc(data: rawptr, _: []^Quick_Pick_Item) {
	a := (^Commands_Answer)(data)
	quick_item_set_release(a.source)
	mem.dynamic_arena_destroy(&a.arena)
	free(a, heap())
}

@(private = "file")
get_picks :: proc(p: ^Picker_Quick_Access_Provider, filter: string, _: ^base.Disposable_Store, token: base.Cancellation_Token, _: ^Quick_Access_Run_Options) -> Picks_Result {
	provider := (^Commands_Quick_Access_Provider)(p)
	r := make_new(Commands_Request)
	r^ = {provider, base.cancellation_token_retain(token), clone(filter), base.promise_create(Picks_Answer)}
	end :: proc(r: ^Commands_Request) {
		base.promise_release(r.result)
		base.cancellation_token_release(r.token)
		drop(r.filter)
		free(r, heap())
	}
	all := provider.get_command_picks(provider, token)
	result := base.promise_retain(r.result)
	base.promise_then(all, r, proc(data: rawptr, all: Picks, err: base.Error) {
		r := (^Commands_Request)(data)
		if err != nil do base.promise_reject(r.result, err)
		else do base.promise_resolve(r.result, make_answer(r, all))
		end(r)
	}, proc(data: rawptr) {end((^Commands_Request)(data))})
	base.promise_release(all)
	return result
}

@(private = "file")
make_answer :: proc(r: ^Commands_Request, all: Picks) -> Picks_Answer {
	p := r.provider
	a := answer_create(all)
	nothing := Picks{data = a, drop = answer_drop}
	if base.cancellation_token_is_cancellation_requested(r.token) do return nothing
	context.allocator = mem.dynamic_arena_allocator(&a.arena)

	filter := base.string_to_utf16(r.filter, context.temp_allocator)
	filters := []base.Filter{base.matches_base_contiguous_sub_string, base.matches_words}
	picks := make([dynamic]^Command_Quick_Pick, context.temp_allocator)
	scores: []Tf_Idf_Score
	scored := false
	for item in a.source.items {
		if item.type == .Separator do continue
		command := (^Command_Quick_Pick)(item)
		label, in_label := base.filter_or(filters, filter, command.label)
		alias, in_alias := label, in_label
		if command.command_alias == "" do alias, in_alias = nil, false
		else if alias16 := base.string_to_utf16(command.command_alias, context.temp_allocator); alias16 != command.label {
			alias, in_alias = base.filter_or(filters, filter, alias16)
		}
		if in_label || in_alias {
			pick := new_clone(command^)
			pick.highlights = {label = label if in_label else nil, detail = alias if p.show_alias && in_alias else nil}
			append(&picks, pick)
		} else if r.filter == command.command_id {
			append(&picks, new_clone(command^))
		} else if len(filter) >= 3 {
			if !scored {
				scored = true
				scores = compute_scores(p, a.source.items, r.filter, r.token)
				if base.cancellation_token_is_cancellation_requested(r.token) do return nothing
			}
			for s in scores do if s.key == command.command_id {
				pick := new_clone(command^)
				pick.tf_idf_score = s.score
				append(&picks, pick)
				break
			}
		}
	}

	// Commands with the same label show their ids.
	by_label := make(map[string]^Command_Quick_Pick, context.temp_allocator)
	for pick in picks {
		pick.provider = p
		pick.last_use = commands_history_peek(p.history, pick.command_id)
		label := utf8(pick.label)
		if other, ok := by_label[label]; ok {
			pick.description = base.string_to_utf16(pick.command_id)
			other.description = base.string_to_utf16(other.command_id)
		} else {
			by_label[label] = pick
		}
	}
	context.user_ptr = p
	slice.stable_sort_by_cmp(picks[:], compare_picks)

	out := make([dynamic]^Quick_Pick_Item, context.temp_allocator)
	separate :: proc(out: ^[dynamic]^Quick_Pick_Item, label: string) {
		s := new(Quick_Access_Item)
		s.type, s.label = .Separator, base.string_to_utf16(label)
		append(out, s)
	}
	add_other, add_similar, add_common := false, true, p.suggested_command_ids != nil
	for pick, i in picks {
		recent := pick.last_use > 0
		common := slice.contains(p.suggested_command_ids, pick.command_id)
		if i == 0 && recent {
			separate(&out, "recently used")
			add_other = true
		}
		if add_similar && pick.tf_idf_score > 0 {
			separate(&out, "similar commands")
			add_similar = false
		}
		if add_common && pick.tf_idf_score == 0 && !recent && common {
			separate(&out, "commonly used")
			add_other, add_common = true, false
		}
		if add_other && pick.tf_idf_score == 0 && !recent && !common {
			separate(&out, "other commands")
			add_other = false
		}
		complete_pick(pick, recent)
		append(&out, pick)
	}
	answer := Picks{items = slice.clone(out[:]), data = a, drop = answer_drop}
	if p.has_additional_command_picks == nil || !p->has_additional_command_picks(r.filter, r.token) do return answer

	so_far := make([]^Quick_Pick_Item, len(picks), context.temp_allocator)
	for pick, i in picks do so_far[i] = pick
	additional := p->get_additional_command_picks(a.source.items, so_far, r.filter, r.token)
	more := make_new(Additional_Request)
	more^ = {p, base.cancellation_token_retain(r.token), add_similar, base.promise_create(Picks)}
	result := base.promise_retain(more.result)
	base.promise_then(additional, more, proc(data: rawptr, picks: Picks, err: base.Error) {
		r := (^Additional_Request)(data)
		if err != nil do base.promise_reject(r.result, err)
		else do base.promise_resolve(r.result, make_additional(r, picks))
		additional_end(r)
	}, proc(data: rawptr) {additional_end((^Additional_Request)(data))})
	base.promise_release(additional)
	return Fast_And_Slow_Picks{picks = answer, additional_picks = result}
}

@(private = "file")
Additional_Request :: struct {
	provider:    ^Commands_Quick_Access_Provider,
	token:       base.Cancellation_Token, // retained
	add_similar: bool,
	result:      ^base.Promise(Picks),
}

@(private = "file")
additional_end :: proc(r: ^Additional_Request) {
	base.promise_release(r.result)
	base.cancellation_token_release(r.token)
	free(r, heap())
}

@(private = "file")
make_additional :: proc(r: ^Additional_Request, picks: Picks) -> Picks {
	a := answer_create(picks)
	if base.cancellation_token_is_cancellation_requested(r.token) do return {data = a, drop = answer_drop}
	context.allocator = mem.dynamic_arena_allocator(&a.arena)
	out := make([dynamic]^Quick_Pick_Item)
	if r.add_similar && (len(a.source.items) == 0 || a.source.items[0].type != .Separator) {
		s := new(Quick_Access_Item)
		s.type, s.label = .Separator, base.string_to_utf16("similar commands")
		append(&out, s)
	}
	for item in a.source.items {
		if item.type == .Separator {
			append(&out, item)
			continue
		}
		pick := new_clone((^Command_Quick_Pick)(item)^)
		pick.provider = r.provider
		complete_pick(pick, false)
		append(&out, pick)
	}
	return {items = out[:], data = a, drop = answer_drop}
}

@(private = "file")
compare_picks :: proc(a, b: ^Command_Quick_Pick) -> slice.Ordering {
	before :: proc(yes: bool) -> slice.Ordering {return .Less if yes else .Greater}
	by_label :: proc(a, b: ^Command_Quick_Pick) -> slice.Ordering {
		order := base.compare_ignore_case(a.label, b.label)
		return .Less if order < 0 else .Greater if order > 0 else .Equal
	}
	// Results that are only similar go to the bottom.
	if a.tf_idf_score > 0 && b.tf_idf_score > 0 {
		return by_label(a, b) if a.tf_idf_score == b.tf_idf_score else before(a.tf_idf_score > b.tf_idf_score)
	}
	if a.tf_idf_score > 0 || b.tf_idf_score > 0 do return before(b.tf_idf_score > 0)
	if a.last_use != b.last_use do return before(a.last_use > b.last_use)

	p := (^Commands_Quick_Access_Provider)(context.user_ptr)
	common_a, common_b := slice.contains(p.suggested_command_ids, a.command_id), slice.contains(p.suggested_command_ids, b.command_id)
	if common_a && common_b do return .Equal // in the given order
	if common_a != common_b do return before(common_a)
	developer_a, developer_b := a.command_category == platform.CATEGORY_DEVELOPER.value, b.command_category == platform.CATEGORY_DEVELOPER.value
	if developer_a != developer_b do return before(developer_b)
	return by_label(a, b)
}

// Everything for the list. Allocates with context.allocator, the arena of the answer.
@(private = "file")
complete_pick :: proc(pick: ^Command_Quick_Pick, recent: bool) {
	@(static) remove_button := Quick_Input_Button{icon_class = "codicon codicon-close", tooltip = "Remove from Recently Used"}
	p := pick.provider
	label := utf8(pick.label)
	pick.id = pick.command_id
	if pick.tooltip == nil && pick.command_description.value != "" do pick.tooltip = pick.command_description.value
	if p.services.keybindings != nil do pick.keybinding = platform.keybinding_service_lookup_keybinding(p.services.keybindings, pick.command_id)
	keys := resolved_keybinding_aria_label(pick.keybinding)
	pick.aria_label = strings.concatenate({label, ", ", keys}) if keys != "" else strings.clone(label)
	pick.detail = base.string_to_utf16(pick.command_alias) if p.show_alias && pick.command_alias != label else ""
	pick.accept = run_command
	if !recent do return
	// The last button, at the right
	pick.own_trigger, pick.own_buttons = pick.trigger, len(pick.buttons)
	pick.buttons = slice.concatenate([][]^Quick_Input_Button{pick.buttons, {&remove_button}})
	pick.trigger = proc(item: ^Quick_Access_Item, button_index: int, key_mods: Key_Mods) -> Trigger_Result {
		pick := (^Command_Quick_Pick)(item)
		if button_index == pick.own_buttons {
			commands_history_remove(pick.provider.history, pick.command_id)
			return .Remove_Item
		}
		return pick.own_trigger(item, button_index, key_mods) if pick.own_trigger != nil else Trigger_Action.No_Action
	}
}

@(private = "file")
run_command :: proc(item: ^Quick_Access_Item, _: Key_Mods, _: Quick_Pick_Accept_Event) {
	Failure :: struct {
		services: ^platform.Services,
		label:    string, // owned
	}
	pick := (^Command_Quick_Pick)(item)
	services := pick.provider.services
	commands_history_push(pick.provider.history, pick.command_id)
	f := make_new(Failure)
	f^ = {services, clone(utf8(pick.label))}
	p := platform.command_service_execute_command(services.commands, pick.command_id, ..pick.args)
	end :: proc(data: rawptr) {
		f := (^Failure)(data)
		drop(f.label)
		free(f, heap())
	}
	base.promise_then(p, f, proc(data: rawptr, _: base.Js_Value, err: base.Error) {
		f := (^Failure)(data)
		if err != nil && !base.is_cancellation_error(err) {
			if f.services.dialog == nil do notify_error(f.services, err)
			else do base.promise_release(platform.dialog_service_error(f.services.dialog, fmt.tprintf("Command '%s' resulted in an error", f.label), base.to_error_message(err)))
		}
		end(data)
	}, end)
	base.promise_release(p)
}

// #region Similar commands

@(private = "file")
search_text :: proc(pick: ^Command_Quick_Pick) -> string { // temp
	b := strings.builder_make(context.temp_allocator)
	label, description := utf8(pick.label), pick.command_description
	strings.write_string(&b, label)
	if pick.command_alias != "" && pick.command_alias != label do fmt.sbprintf(&b, " - %s", pick.command_alias)
	if description.value != "" && description.value != label {
		fmt.sbprintf(&b, " - %s", description.value)
		// Only if it is not the same
		if original := platform.localized_string_original(description); original != description.value do fmt.sbprintf(&b, " (%s)", original)
	}
	return strings.to_string(b)
}

@(private = "file")
compute_scores :: proc(p: ^Commands_Quick_Access_Provider, items: []^Quick_Pick_Item, filter: string, token: base.Cancellation_Token) -> []Tf_Idf_Score { // temp
	// Only index commands that are new or changed. The last one wins for the same id.
	texts := make(map[string]string, context.temp_allocator)
	order := make(map[string]int, context.temp_allocator)
	for item in items do if item.type != .Separator {
		pick := (^Command_Quick_Pick)(item)
		texts[pick.command_id] = search_text(pick)
		if pick.command_id not_in order do order[pick.command_id] = len(order)
	}
	for key in base.js_map_keys(&p.tf_idf.documents, context.temp_allocator) do if key not_in texts do tf_idf_delete_document(&p.tf_idf, key)
	for item in items do if item.type != .Separator {
		id := (^Command_Quick_Pick)(item).command_id
		if !tf_idf_has_text(&p.tf_idf, id, texts[id]) do tf_idf_update_document(&p.tf_idf, id, {texts[id]})
	}

	scores := tf_idf_calculate_scores(&p.tf_idf, filter, token)
	if len(scores) > TF_IDF_MAX_RESULTS {
		// Equal scores are cut off in the order of the commands.
		context.user_ptr = &order
		slice.stable_sort_by(scores, proc(a, b: Tf_Idf_Score) -> bool {
			order := (^map[string]int)(context.user_ptr)
			return order[a.key] < order[b.key]
		})
	}
	normalize_tf_idf_scores(scores)
	count := 0
	for count < len(scores) && count < TF_IDF_MAX_RESULTS && scores[count].score > TF_IDF_THRESHOLD do count += 1
	return scores[:count]
}

// #endregion

// #region History

COMMANDS_HISTORY_SETTING :: "workbench.commandPalette.history"
@(private = "file")
DEFAULT_COMMANDS_HISTORY_LENGTH :: 50
@(private = "file")
HISTORY_CACHE_KEY :: "commandPalette.mru.cache"
@(private = "file")
HISTORY_COUNTER_KEY :: "commandPalette.mru.counter"

// The commands that ran last, over sessions. See quick_input_service_commands_history.
Commands_History :: struct {
	services:    ^platform.Services,
	cache:       base.Lru_Cache(string, int), // the keys are owned
	counter:     int,
	has_changes: bool,
	store:       base.Disposable_Store,
}

@(private = "file")
history_length :: proc(services: ^platform.Services) -> int {
	return max(0, int(platform.configuration_service_get_number(services.configuration, COMMANDS_HISTORY_SETTING, DEFAULT_COMMANDS_HISTORY_LENGTH)))
}

@(private)
commands_history_create :: proc(services: ^platform.Services) -> ^Commands_History {
	h := make_new(Commands_History)
	h.services = services
	h.store.items.allocator = heap()
	base.lru_cache_init(&h.cache, history_length(services), 1, heap())
	h.cache.on_drop = proc(_: rawptr, key: string, _: int) {drop(key)}

	stored := platform.storage_service_get_object(services.storage, HISTORY_CACHE_KEY, .Profile, context.temp_allocator)
	if object, ok := stored.(^base.Js_Object); ok && object != nil {
		Entry :: struct {
			key:   string,
			value: int,
		}
		entries := make([dynamic]Entry, context.temp_allocator)
		if list, is_list := base.js_object_get(object, "entries").(^base.Js_Array); is_list && list != nil {
			for item in list.items {
				entry := item.(^base.Js_Object) or_continue
				key := base.js_object_get(entry, "key").(string) or_continue
				value := base.js_object_get(entry, "value").(f64) or_continue
				append(&entries, Entry{key, int(value)})
			}
		}
		if uses_lru, _ := base.js_object_get(object, "usesLRU").(bool); !uses_lru {
			slice.stable_sort_by(entries[:], proc(a, b: Entry) -> bool {return a.value < b.value})
		}
		for e in entries do base.lru_cache_set(&h.cache, clone(e.key), e.value)
	}
	h.counter = int(platform.storage_service_get_number(services.storage, HISTORY_COUNTER_KEY, .Profile, 1))

	base.store_add(&h.store, base.subscribe(&services.configuration.on_did_change_configuration, h, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		h := (^Commands_History)(data)
		if !platform.configuration_change_event_affects_configuration(e, COMMANDS_HISTORY_SETTING) do return
		length := history_length(h.services)
		if h.cache.limit == length do return
		base.lru_cache_set_limit(&h.cache, length)
		h.has_changes = true
	}))
	// It changes with every command, so it is saved only at the end.
	base.store_add(&h.store, base.subscribe(&services.storage.on_will_save_state, h, proc(data: rawptr, reason: platform.Will_Save_State_Reason) {
		if reason == .Shutdown do save_history((^Commands_History)(data))
	}))
	return h
}

@(private)
commands_history_destroy :: proc(h: ^Commands_History) {
	save_history(h)
	base.store_destroy(&h.store)
	base.lru_cache_destroy(&h.cache)
	free_later(h)
}

commands_history_push :: proc(h: ^Commands_History, command_id: string) {
	base.lru_cache_set(&h.cache, clone(command_id), h.counter)
	h.counter += 1
	h.has_changes = true
}

// Greater for commands that ran later; 0 = not in the history.
commands_history_peek :: proc(h: ^Commands_History, command_id: string) -> int {
	value, _ := base.lru_cache_peek(&h.cache, command_id)
	return value
}

commands_history_remove :: proc(h: ^Commands_History, command_id: string) {
	key, _, _ := base.lru_cache_remove(&h.cache, command_id)
	drop(key)
	h.has_changes = true
}

commands_history_clear :: proc(h: ^Commands_History) {
	base.lru_cache_clear(&h.cache)
	h.counter = 1
	h.has_changes = true
}

@(private = "file")
save_history :: proc(h: ^Commands_History) {
	if !h.has_changes do return
	h.has_changes = false
	context.allocator = context.temp_allocator
	entries := new(base.Js_Array)
	cursor: base.Js_Map_Cursor
	for key, value in base.lru_cache_next(&h.cache, &cursor) {
		entry := base.js_object_create()
		base.js_object_set(entry, "key", key)
		base.js_object_set(entry, "value", f64(value))
		append(&entries.items, entry)
	}
	object := base.js_object_create()
	base.js_object_set(object, "usesLRU", true)
	base.js_object_set(object, "entries", entries)
	platform.storage_service_store(h.services.storage, HISTORY_CACHE_KEY, object, .Profile, .User)
	platform.storage_service_store(h.services.storage, HISTORY_COUNTER_KEY, f64(h.counter), .Profile, .User)
}

// #endregion

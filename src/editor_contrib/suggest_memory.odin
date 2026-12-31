// Ported from vscode/src/vs/editor/contrib/suggest/browser/suggestMemory.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:fmt"
import "core:slice"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
STORAGE_PREFIX :: "suggest/memories"

@(private = "file")
Mem_Item :: struct {
	type:        ec.Completion_Item_Kind,
	insert_text: string16, // owned
	touch:       int,
}

// Remembers which suggestions were accepted, to select them again. The strategy is the setting editor.suggestSelection.
Suggest_Memory_Service :: struct {
	storage:       ^platform.Storage_Service,
	configuration: ^platform.Configuration_Service,
	persist_soon:  base.Run_Once_Scheduler,
	listener:      base.Disposable,

	strategy:      Maybe(ec.Suggest_Selection),
	seq:           int,
	recent:        base.Lru_Cache(string, Mem_Item), // Recently_Used
	by_prefix:     base.Ternary_Search_Tree(string, Mem_Item), // Recently_Used_By_Prefix
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// The service of the window, created on first use. It lives as long as the window, and saves with the storage.
suggest_memory_service_get :: proc(services: ^platform.Services) -> ^Suggest_Memory_Service {
	if s := platform.services_get(services, Suggest_Memory_Service); s != nil do return s
	s := suggest_memory_service_create(services.storage, services.configuration)
	platform.services_set(services, s)
	return s
}

suggest_memory_service_create :: proc(storage: ^platform.Storage_Service, configuration: ^platform.Configuration_Service) -> ^Suggest_Memory_Service {
	s := new(Suggest_Memory_Service, heap())
	s.storage, s.configuration = storage, configuration
	base.lru_cache_init(&s.recent, 300, 0.66, heap())
	s.recent.on_drop = proc(_: rawptr, key: string, value: Mem_Item) {
		delete(key, heap())
		base.text_delete_utf16(value.insert_text, heap())
	}
	s.by_prefix = base.ternary_search_tree_for_strings(Mem_Item, heap())
	base.run_once_scheduler_init(&s.persist_soon, s, proc(data: rawptr) {save_state(cast(^Suggest_Memory_Service)data)}, 500)
	s.listener = base.subscribe(&storage.on_will_save_state, s, proc(data: rawptr, reason: platform.Will_Save_State_Reason) {
		if reason == .Shutdown do save_state(cast(^Suggest_Memory_Service)data)
	})
	return s
}

suggest_memory_service_destroy :: proc(s: ^Suggest_Memory_Service) {
	base.dispose(&s.listener)
	base.run_once_scheduler_destroy(&s.persist_soon)
	base.lru_cache_destroy(&s.recent)
	clear_prefixes(s)
	free(s, heap())
}

@(private = "file")
clear_prefixes :: proc(s: ^Suggest_Memory_Service) {
	for entry in base.ternary_search_tree_entries(&s.by_prefix, context.temp_allocator) do base.text_delete_utf16(entry.value.insert_text, heap())
	base.ternary_search_tree_clear(&s.by_prefix)
}

suggest_memory_service_memorize :: proc(s: ^Suggest_Memory_Service, model: ^ec.Text_Model, pos: ec.Position, item: ^Suggest_Item) {
	switch with_strategy(s, model, pos) {
	case .First:
	case .Recently_Used: remember_recent(s, recent_key(model, item, heap()), new_item(s, item))
	case .Recently_Used_By_Prefix: remember_prefix(s, prefix_key(model, pos), new_item(s, item))
	}
	base.run_once_scheduler_schedule(&s.persist_soon)
}

suggest_memory_service_select :: proc(s: ^Suggest_Memory_Service, model: ^ec.Text_Model, pos: ec.Position, items: []^Suggest_Item) -> int {
	switch with_strategy(s, model, pos) {
	case .First:
	case .Recently_Used: return select_recent(s, model, pos, items)
	case .Recently_Used_By_Prefix: return select_by_prefix(s, model, pos, items)
	}
	return select_first(items)
}

// ---------------------------------------------------------------------------------------------------------------------
// The strategies

@(private = "file")
new_item :: proc(s: ^Suggest_Memory_Service, item: ^Suggest_Item) -> Mem_Item {
	s.seq += 1
	return {type = item.completion.kind, insert_text = base.text_clone(item.completion.insert_text, heap()), touch = s.seq - 1}
}

// Takes ownership of the key and the item.
@(private = "file")
remember_recent :: proc(s: ^Suggest_Memory_Service, key: string, item: Mem_Item) {
	base.lru_cache_set(&s.recent, key, item)
}

// Takes ownership of the item.
@(private = "file")
remember_prefix :: proc(s: ^Suggest_Memory_Service, key: string, item: Mem_Item) {
	if old, replaced := base.ternary_search_tree_set(&s.by_prefix, key, item).?; replaced do base.text_delete_utf16(old.insert_text, heap())
}

@(private = "file")
recent_key :: proc(model: ^ec.Text_Model, item: ^Suggest_Item, allocator: runtime.Allocator) -> string {
	return fmt.aprintf("%s/%s", ec.text_model_get_language_id(model), base.utf16_to_string(item.text_label, context.temp_allocator), allocator = allocator)
}

@(private = "file")
prefix_key :: proc(model: ^ec.Text_Model, pos: ec.Position) -> string {
	word := ec.text_model_get_word_until_position(model, pos)
	return fmt.tprintf("%s/%s", ec.text_model_get_language_id(model), base.utf16_to_string(word.word, context.temp_allocator))
}

@(private = "file")
select_first :: proc(items: []^Suggest_Item) -> int {
	for item, i in items {
		// stop when leaving the group of top matches
		if item.score.score != items[0].score.score do break
		// stop when seeing an auto-select-item
		if item.completion.preselect do return i
	}
	return 0
}

@(private = "file")
select_recent :: proc(s: ^Suggest_Memory_Service, model: ^ec.Text_Model, pos: ec.Position, items: []^Suggest_Item) -> int {
	if len(items) == 0 do return 0

	// substr(column - 10, column - 1), where a negative start counts from the end
	line := ec.text_model_get_line_content(model, pos.line_number)
	start := pos.column - 10
	if start < 0 do start = max(len(line) + start, 0)
	start = min(start, len(line))
	suffix := line[start:min(start + max(pos.column - 1, 0), len(line))]
	if len(suffix) > 0 && base.text_is_white_space(u32(suffix[len(suffix) - 1])) do return select_first(items)

	index_recency, seq := -1, -1
	for item, i in items {
		// consider only top items
		if item.score.score != items[0].score.score do break
		remembered, found := base.lru_cache_peek(&s.recent, recent_key(model, item, context.temp_allocator))
		if found && remembered.touch > seq && remembered.type == item.completion.kind && remembered.insert_text == item.completion.insert_text {
			seq = remembered.touch
			index_recency = i
		}
		// stop when seeing an auto-select-item
		if item.completion.preselect do return i
	}
	return max(index_recency, 0)
}

@(private = "file")
select_by_prefix :: proc(s: ^Suggest_Memory_Service, model: ^ec.Text_Model, pos: ec.Position, items: []^Suggest_Item) -> int {
	if len(ec.text_model_get_word_until_position(model, pos).word) == 0 do return select_first(items)
	key := prefix_key(model, pos)
	remembered, found := base.ternary_search_tree_get(&s.by_prefix, key)
	if !found do remembered, found = base.ternary_search_tree_find_substr(&s.by_prefix, key)
	if found {
		for item, i in items do if item.completion.kind == remembered.type && item.completion.insert_text == remembered.insert_text do return i
	}
	return select_first(items)
}

// ---------------------------------------------------------------------------------------------------------------------
// Persisting: [[key, {type, insertText, touch}], ...]

@(private = "file")
with_strategy :: proc(s: ^Suggest_Memory_Service, model: ^ec.Text_Model, pos: ec.Position) -> ec.Suggest_Selection {
	mode: ec.Suggest_Selection
	switch platform.configuration_service_get_string(s.configuration, "editor.suggestSelection", "", {
		override_identifier = ec.text_model_get_language_id_at_position(model, pos.line_number, pos.column),
		resource            = model.uri,
	}) {
	case "recentlyUsed": mode = .Recently_Used
	case "recentlyUsedByPrefix": mode = .Recently_Used_By_Prefix
	case: mode = .First
	}
	if current, ok := s.strategy.?; ok && current == mode do return mode

	save_state(s)
	base.lru_cache_clear(&s.recent)
	clear_prefixes(s)
	s.seq = 0
	s.strategy = mode
	load_state(s, mode)
	return mode
}

@(private = "file")
storage_scope :: proc(s: ^Suggest_Memory_Service) -> platform.Storage_Scope {
	return .Profile if platform.configuration_service_get_bool(s.configuration, "editor.suggest.shareSuggestSelections") else .Workspace
}

@(private = "file")
storage_key :: proc(mode: ec.Suggest_Selection) -> string {
	#partial switch mode {
	case .Recently_Used: return STORAGE_PREFIX + "/recentlyUsed"
	case .Recently_Used_By_Prefix: return STORAGE_PREFIX + "/recentlyUsedByPrefix"
	}
	return STORAGE_PREFIX + "/first"
}

@(private = "file")
load_state :: proc(s: ^Suggest_Memory_Service, mode: ec.Suggest_Selection) {
	if mode == .First do return
	stored := platform.storage_service_get_object(s.storage, storage_key(mode), storage_scope(s), heap())
	defer base.js_value_destroy(stored, heap())
	entries, is_array := stored.(^base.Js_Array)
	if !is_array do return

	for value in entries.items {
		// things can go wrong with JSON...
		pair := value.(^base.Js_Array) or_continue
		if len(pair.items) != 2 do continue
		key := pair.items[0].(string) or_continue
		object := pair.items[1].(^base.Js_Object) or_continue
		insert_text := base.js_object_get(object, "insertText").(string) or_continue
		kind: ec.Completion_Item_Kind
		#partial switch type in base.js_object_get(object, "type") {
		case f64:
			if type < 0 || type > f64(max(ec.Completion_Item_Kind)) do continue
			kind = ec.Completion_Item_Kind(int(type))
		case string: kind = ec.completion_item_kind_from_string(type) or_else .Property
		case: continue
		}
		item := Mem_Item{type = kind, insert_text = base.string_to_utf16(insert_text, heap())}
		if mode == .Recently_Used {
			remember_recent(s, base.text_clone(key, heap()), item)
		} else {
			item.touch = int(base.js_object_get(object, "touch").(f64) or_else 0)
			s.seq = max(s.seq, item.touch + 1)
			remember_prefix(s, key, item)
		}
	}
	if mode == .Recently_Used do s.seq = base.lru_cache_len(&s.recent)
}

@(private = "file")
save_state :: proc(s: ^Suggest_Memory_Service) {
	mode, has_strategy := s.strategy.?
	if !has_strategy || mode == .First do return
	temp := context.temp_allocator
	out := base.js_array_create(temp)
	add :: proc(out: ^base.Js_Array, key: string, item: Mem_Item, touch: int) {
		temp := context.temp_allocator
		object := base.js_object_create(temp)
		base.js_object_set(object, "type", f64(item.type))
		base.js_object_set(object, "insertText", base.utf16_to_string(item.insert_text, temp))
		base.js_object_set(object, "touch", f64(touch))
		pair := base.js_array_create(temp)
		append(&pair.items, key, object)
		append(&out.items, pair)
	}

	if mode == .Recently_Used {
		cursor: base.Js_Map_Cursor
		for key, item in base.lru_cache_next(&s.recent, &cursor) do add(out, key, item, item.touch)
	} else {
		// sort by last recently used (touch), then take the top 200 item and normalize their touch. Upstream gives the most recent one
		// the lowest touch, so the next save drops the wrong ones.
		entries := base.ternary_search_tree_entries(&s.by_prefix, temp)
		slice.stable_sort_by(entries, proc(a, b: base.Ternary_Search_Tree_Entry(string, Mem_Item)) -> bool {return a.value.touch > b.value.touch})
		count := min(len(entries), 200)
		for entry, i in entries[:count] do add(out, entry.key, entry.value, count - 1 - i)
	}
	platform.storage_service_store(s.storage, storage_key(mode), out, storage_scope(s), .Machine)
}

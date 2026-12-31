// Ported from vscode/src/vs/editor/contrib/inlayHints/browser/inlayHintsController.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:math"
import "core:slice"
import "core:time"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

INLAY_HINTS_CONTROLLER_ID :: "editor.contrib.InlayHints"

@(private = "file")
MAX_DECORATORS :: 1500

@(private = "file")
FONT_FAMILY_VAR :: "--code-editorInlayHintsFontFamily"

// ---- hint caching service (per session) ----

// The hints of the last documents by uri and version. Lives with the services: one is made for the first editor.
Inlay_Hints_Cache :: struct {
	entries: base.Lru_Cache(string, []^Inlay_Hint_Item), // owns the keys and one reference to each item
}

inlay_hints_cache_get_service :: proc(services: ^platform.Services) -> ^Inlay_Hints_Cache {
	if c := platform.services_get(services, Inlay_Hints_Cache); c != nil do return c
	c := p2_new(Inlay_Hints_Cache)
	base.lru_cache_init(&c.entries, 50, 1, p2_heap())
	c.entries.on_drop = proc(_: rawptr, key: string, items: []^Inlay_Hint_Item) {
		p2_delete(key)
		items_destroy(items)
	}
	platform.services_set(services, c)
	return c
}

// Call when the editors are gone, before the services are destroyed. Safe to call when no editor was made.
inlay_hints_cache_destroy :: proc(services: ^platform.Services) {
	c := platform.services_get(services, Inlay_Hints_Cache)
	if c == nil do return
	platform.services_set(services, (^Inlay_Hints_Cache)(nil))
	base.lru_cache_destroy(&c.entries)
	p2_free_later(c)
}

@(private = "file")
cache_key :: proc(model: ^ec.Text_Model, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/%d", base.uri_to_string(model.uri, allocator = context.temp_allocator), ec.text_model_get_version_id(model), allocator = allocator)
}

@(private = "file")
items_destroy :: proc(items: []^Inlay_Hint_Item) {
	for item in items do inlay_hint_item_release(item)
	delete(items, p2_heap())
}

// ---- rendered label ----

// The attached data of the injected text: valid during the mouse event. Keep the item with inlay_hint_item_retain.
Rendered_Inlay_Hint_Label_Part :: struct {
	item:  ^Inlay_Hint_Item,
	index: int,
}

// Borrowed from the item, until it is resolved. A resolved label may have fewer parts.
inlay_hint_item_get_part :: proc(item: ^Inlay_Hint_Item, index: int) -> ec.Inlay_Hint_Label_Part {
	switch label in item.hint.label {
	case string16: return {label = label}
	case []ec.Inlay_Hint_Label_Part: if index < len(label) do return label[index]
	}
	return {}
}

// What the mouse is over, if that is a part of a hint.
inlay_hint_label_part_of_target :: proc(target: eb.Mouse_Target) -> (part: Rendered_Inlay_Hint_Label_Part, ok: bool) {
	if target.type != .Content_Text do return
	detail := target.detail.(eb.Mouse_Target_Content_Text_Data) or_return
	injected := detail.injected_text.? or_return
	data := injected.options.attached_data
	if data.data == nil || data.id != typeid_of(Rendered_Inlay_Hint_Label_Part) do return
	return (^Rendered_Inlay_Hint_Label_Part)(data.data)^, true
}

// ---- controller ----

@(private = "file")
Render_Mode :: enum u8 {
	Normal,
	Invisible,
}

// One injected text on the screen.
@(private = "file")
Render_Info :: struct {
	id:             string, // of the decoration, owned
	part:           Rendered_Inlay_Hint_Label_Part, // with one reference to the item
	class_name_ref: eb.Class_Name_Reference,
	fixed_length:   int, // what the text contributes to the length of its hint
}

@(private = "file")
Run :: struct {
	controller: ^Inlay_Hints_Controller, // nil: not wanted any more
	cts:        ^base.Cancellation_Token_Source,
	start:      time.Tick,
}

Inlay_Hints_Controller :: struct {
	editor:            ^eb.Code_Editor,
	services:          ^platform.Services,
	features:          ^ec.Language_Features_Service,
	cache:             ^Inlay_Hints_Cache,
	debounce:          ^ec.Feature_Debounce_Information, // may be nil
	rules:             eb.Dynamic_Css_Rules,
	disposables:       base.Disposable_Store,
	session:           base.Disposable_Store,
	run_store:         base.Disposable_Store, // what belongs to the last answer
	metadata:          base.Js_Map(string, ^Render_Info), // by decoration
	model:             ^ec.Text_Model, // of the session; nil without one
	run:               ^Run, // the request under way
	scheduler:         base.Run_Once_Scheduler,
	cursor_timer:      base.Timeout_Timer,
	cursor_position:   Maybe(ec.Position), // where the user types
	cursor_since:      time.Tick,
	cursor_delay:      f64, // how long hints before the cursor keep their length
	render_mode:       Render_Mode,
	default_mode:      Render_Mode,
	alt_mode:          Render_Mode,
	gesture:           ^Click_Link_Gesture,
	hovered:           Rendered_Inlay_Hint_Label_Part, // under the mouse at its last move, with one reference to the item
	active:            Rendered_Inlay_Hint_Label_Part, // the link, with one reference to the item
	active_is_trigger: bool,
	highlight_range:   Maybe(ec.Range), // the line with the hint under the mouse, while it was rendered for that
	highlight_cts:     ^base.Cancellation_Token_Source,
}

inlay_hints_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Inlay_Hints_Controller {
	return cast(^Inlay_Hints_Controller)eb.code_editor_get_contribution(editor, INLAY_HINTS_CONTROLLER_ID)
}

@(private)
inlay_hints_controller_create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := p2_new(Inlay_Hints_Controller)
	c.editor, c.services, c.features, c.cache = editor, editor.services, p2_features(editor.services), inlay_hints_cache_get_service(editor.services)
	{
		context.allocator = p2_heap()
		eb.dynamic_css_rules_init(&c.rules, eb.code_editor_get_container_dom_node(editor))
	}
	base.js_map_init(&c.metadata, p2_heap())
	base.run_once_scheduler_init(&c.scheduler, c, proc(data: rawptr) {provide(cast(^Inlay_Hints_Controller)data)}, 25)
	if debounces := platform.services_get(editor.services, ec.Language_Feature_Debounce_Service); debounces != nil {
		c.debounce = ec.language_feature_debounce_service_for(debounces, &c.features.inlay_hints_provider, "InlayHint", min = 25)
	}
	p2_listen(&c.disposables, &c.features.inlay_hints_provider.on_did_change, c, proc(data: rawptr, _: int) {update(cast(^Inlay_Hints_Controller)data)})
	// The decorations are gone when the model has changed, so remember where they are before that.
	p2_listen(&c.disposables, &editor.on_will_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {cache_hints_for_fast_restore(cast(^Inlay_Hints_Controller)data)})
	p2_listen(&c.disposables, &editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {update(cast(^Inlay_Hints_Controller)data)})
	p2_listen(&c.disposables, &editor.on_did_change_model_language, c, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {update(cast(^Inlay_Hints_Controller)data)})
	p2_listen(&c.disposables, &editor.on_did_change_configuration, c, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Inlay_Hints] do update(cast(^Inlay_Hints_Controller)data)
	})
	update(c)
	return {data = c, dispose = proc(data: rawptr) {
		self := cast(^Inlay_Hints_Controller)data
		session_clear(self)
		remove_all_decorations(self)
		base.store_destroy(&self.session)
		base.store_destroy(&self.run_store)
		base.store_destroy(&self.disposables)
		base.run_once_scheduler_destroy(&self.scheduler)
		base.timeout_timer_destroy(&self.cursor_timer)
		eb.dynamic_css_rules_destroy(&self.rules)
		base.js_map_destroy(&self.metadata)
		p2_free_later(self)
	}}
}

// ---- session ----

@(private = "file")
set_part :: proc(slot: ^Rendered_Inlay_Hint_Label_Part, part: Rendered_Inlay_Hint_Label_Part) {
	old := slot.item
	if part.item != nil do inlay_hint_item_retain(part.item)
	slot^ = part
	inlay_hint_item_release(old)
}

@(private = "file")
cancel_run :: proc(c: ^Inlay_Hints_Controller) {
	if r := c.run; r != nil {
		c.run = nil
		r.controller = nil
		base.cancellation_token_source_cancel(r.cts)
	}
	base.store_clear(&c.run_store)
}

// The highlight is gone together with the decorations, which are removed after this.
@(private = "file")
session_clear :: proc(c: ^Inlay_Hints_Controller) {
	cache_hints_for_fast_restore(c)
	cancel_run(c)
	base.store_clear(&c.session)
	base.run_once_scheduler_cancel(&c.scheduler)
	base.timeout_timer_cancel(&c.cursor_timer)
	if c.gesture != nil do click_link_gesture_destroy(c.gesture)
	c.gesture = nil
	set_part(&c.hovered, {})
	set_part(&c.active, {})
	c.highlight_range = nil
	base.cancellation_token_source_destroy(c.highlight_cts, true)
	c.highlight_cts = nil
	c.model = nil
}

@(private = "file")
update :: proc(c: ^Inlay_Hints_Controller) {
	session_clear(c)
	remove_all_decorations(c)

	options := eb.code_editor_get_options(c.editor).inlay_hints
	model := eb.code_editor_get_model(c.editor)
	if options.enabled == .Off || model == nil || !ec.language_feature_registry_has(&c.features.inlay_hints_provider, model) do return
	c.model = model
	p2_listen(&c.session, &model.on_will_dispose, c, proc(data: rawptr, _: struct{}) {
		self := cast(^Inlay_Hints_Controller)data
		self.model = nil
		cancel_run(self)
		base.run_once_scheduler_cancel(&self.scheduler)
		base.timeout_timer_cancel(&self.cursor_timer)
	})

	c.render_mode = .Normal
	if options.enabled != .On {
		// different "on" modes: offUnlessPressed, or onUnlessPressed
		c.default_mode, c.alt_mode = .Invisible, .Normal
		if options.enabled == .On_Unless_Pressed do c.default_mode, c.alt_mode = .Normal, .Invisible
		c.render_mode = c.default_mode
		p2_listen(&c.session, &ui.modifier_key_emitter_get_instance().on_change, c, proc(data: rawptr, e: ui.Modifier_Key_Status) {
			self := cast(^Inlay_Hints_Controller)data
			mode := self.alt_mode if e.alt_key && e.ctrl_key && !(e.shift_key || e.meta_key) else self.default_mode
			if self.model == nil || mode == self.render_mode do return
			self.render_mode = mode
			copies := copy_hints_with_current_anchor(self)
			update_decorators(self, {ec.text_model_get_full_model_range(self.model)}, copies)
			items_destroy(copies)
			base.run_once_scheduler_schedule(&self.scheduler, 0)
		})
	}

	// If possible, quickly update from the cache
	if cached, ok := base.lru_cache_get(&c.cache.entries, cache_key(model)); ok {
		update_decorators(c, {ec.text_model_get_full_model_range(model)}, cached)
	}

	if c.debounce != nil do c.scheduler.delay = f64(ec.feature_debounce_information_get(c.debounce, model))
	base.run_once_scheduler_schedule(&c.scheduler, 0)

	p2_listen(&c.session, &c.editor.on_did_scroll_change, c, proc(data: rawptr, e: ec.Scroll_Event) {
		// Update when scroll position changes. That scroll_top_changed is a weak heuristic to differentiate between scrolling due to
		// typing or due to "actual" scrolling.
		self := cast(^Inlay_Hints_Controller)data
		if e.scroll_top_changed || !base.run_once_scheduler_is_scheduled(&self.scheduler) do base.run_once_scheduler_schedule(&self.scheduler)
	})
	p2_listen(&c.session, &c.editor.on_did_change_model_content, c, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		// Mark current cursor position and time after which the whole can be updated/redrawn
		self := cast(^Inlay_Hints_Controller)data
		self.cursor_delay = max(self.scheduler.delay, 800)
		self.cursor_position = eb.code_editor_get_position(self.editor)
		self.cursor_since = time.tick_now()
		base.timeout_timer_cancel_and_set(&self.cursor_timer, self, proc(data: rawptr) {
			base.run_once_scheduler_schedule(&(^Inlay_Hints_Controller)(data).scheduler, 0)
		}, self.cursor_delay)
		base.run_once_scheduler_schedule(&self.scheduler)
	})

	// Mouse gestures
	p2_listen(&c.session, &c.editor.on_mouse_up, c, on_mouse_up)
	install_link_gesture(c)
	p2_listen(&c.session, &c.editor.on_context_menu, c, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		self := cast(^Inlay_Hints_Controller)data
		if part, ok := inlay_hint_label_part_of_target(e.target); ok && e.event.target != nil {
			inlay_hints_show_go_to_context_menu(self.services, self.editor, e.event.target, part.item, part.index)
		}
	})
}

// Asks the providers.
@(private = "file")
provide :: proc(c: ^Inlay_Hints_Controller) {
	cancel_run(c)
	if c.model == nil do return
	r := p2_new(Run)
	r^ = {c, base.cancellation_token_source_create(), time.tick_now()}
	c.run = r
	run_destroy :: proc(data: rawptr) {
		self := cast(^Run)data
		if self.controller != nil do self.controller.run = nil
		base.cancellation_token_source_destroy(self.cts)
		free(self, p2_heap())
	}
	getting := inlay_hints_fragments_create(c.features, c.model, get_hints_ranges(c), base.cancellation_token_source_token(r.cts))
	base.promise_then(getting, r, proc(data: rawptr, hints: ^Inlay_Hints_Fragments, err: base.Error) {
		self := cast(^Run)data
		c, start := self.controller, self.start
		defer run_destroy(self)
		if c == nil do return
		if err != nil {
			if !base.is_cancellation_error(err) do base.on_unexpected_error(err)
			return
		}
		if c.model == nil do return
		if c.debounce != nil {
			c.scheduler.delay = f64(ec.feature_debounce_information_update(c.debounce, c.model, time.duration_milliseconds(time.tick_since(start))))
		}
		// Listen to provider changes
		for provider in hints.providers {
			base.store_add(&c.run_store, base.event_subscribe(provider.on_did_change_inlay_hints, c, proc(data: rawptr, _: struct{}) {
				// Ignore the event when a request is already scheduled
				self := cast(^Inlay_Hints_Controller)data
				if !base.run_once_scheduler_is_scheduled(&self.scheduler) do base.run_once_scheduler_schedule(&self.scheduler)
			}))
		}
		update_decorators(c, hints.ranges, hints.items)
		cache_hints_for_fast_restore(c)
	}, run_destroy)
	base.promise_release(getting)
}

@(private = "file")
get_hints_ranges :: proc(c: ^Inlay_Hints_Controller) -> []ec.Range {
	extra :: 30
	visible := eb.code_editor_get_visible_ranges_plus_viewport_above_below(c.editor, context.temp_allocator)
	slice.stable_sort_by(visible, proc(a, b: ec.Range) -> bool {return ec.range_compare_ranges_using_starts(a, b) < 0})
	result := make([dynamic]ec.Range, context.temp_allocator)
	for range in visible {
		extended := ec.text_model_validate_range(c.model, {range.start_line_number - extra, range.start_column, range.end_line_number + extra, range.end_column})
		if n := len(result); n == 0 || !ec.range_are_intersecting_or_touching(result[n - 1], extended) do append(&result, extended)
		else do result[n - 1] = ec.range_plus_range(result[n - 1], extended)
	}
	return result[:]
}

// ---- gestures ----

@(private = "file")
install_link_gesture :: proc(c: ^Inlay_Hints_Controller) {
	c.gesture = click_link_gesture_create(c.editor)
	base.subscribe(&c.gesture.on_mouse_move_or_relevant_key_down, c, proc(data: rawptr, e: Click_Link_Move_Event) {
		self := cast(^Inlay_Hints_Controller)data
		// On a key the event does not know the text any more, but the mouse is where it was.
		if e.keyboard == nil {
			under, _ := inlay_hint_label_part_of_target(e.mouse.target)
			set_part(&self.hovered, under)
		}
		part := self.hovered
		if part.item == nil || self.model == nil {
			clear_highlight(self)
			return
		}
		line := ec.text_model_validate_position(self.model, part.item.hint.position).line_number
		range := ec.Range{line, 1, line, ec.text_model_get_line_max_column(self.model, line)}
		if old, ok := self.highlight_range.?; ok && old.start_line_number != line do clear_highlight(self)

		// Resolve the item
		if self.highlight_cts == nil do self.highlight_cts = base.cancellation_token_source_create()
		base.promise_release(inlay_hint_item_resolve(self.services, part.item, base.cancellation_token_source_token(self.highlight_cts)))

		// Render the link => when the modifier is pressed and when there is a command or location
		label := inlay_hint_item_get_part(part.item, part.index)
		set_part(&self.active, part if label.command != nil || label.location != nil else {})
		self.active_is_trigger = e.mouse.has_trigger_modifier
		self.highlight_range = range
		update_line(self, range)
	})
	base.subscribe(&c.gesture.on_cancel, c, proc(data: rawptr, _: struct{}) {clear_highlight(cast(^Inlay_Hints_Controller)data)})
	base.subscribe(&c.gesture.on_execute, c, proc(data: rawptr, e: ^Click_Link_Mouse_Event) {
		self := cast(^Inlay_Hints_Controller)data
		under, ok := inlay_hint_label_part_of_target(e.target)
		if !ok do return
		part := inlay_hint_item_get_part(under.item, under.index)
		if location, has_location := part.location.?; has_location {
			inlay_hints_go_to_definition_with_location(self.services, e.has_side_by_side_modifier, self.editor, location)
		} else if command, has_command := part.command.?; has_command {
			p2_run_command(self.services, command, under.item.source)
		}
	})
}

@(private = "file")
clear_highlight :: proc(c: ^Inlay_Hints_Controller) {
	base.cancellation_token_source_destroy(c.highlight_cts, true)
	c.highlight_cts = nil
	range, ok := c.highlight_range.?
	if !ok do return
	c.highlight_range = nil
	set_part(&c.active, {})
	if c.model != nil do update_line(c, range)
}

// Renders the hints of a line again.
@(private = "file")
update_line :: proc(c: ^Inlay_Hints_Controller, range: ec.Range) {
	items := make([dynamic]^Inlay_Hint_Item, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for _, info in base.js_map_next(&c.metadata, &cursor) {
		if ec.range_contains_range(range, info.part.item.anchor.range) && !slice.contains(items[:], info.part.item) do append(&items, info.part.item)
	}
	update_decorators(c, {range}, items[:])
}

@(private = "file")
Insertion :: struct {
	services: ^platform.Services,
	editor:   ^eb.Code_Editor,
	item:     ^Inlay_Hint_Item, // retained
	model:    ^ec.Text_Model, // only to compare
	version:  int,
}

@(private = "file")
insertion_destroy :: proc(data: rawptr) {
	i := cast(^Insertion)data
	inlay_hint_item_release(i.item)
	free(i, p2_heap())
}

// A double click inserts the hint.
@(private = "file")
on_mouse_up :: proc(data: rawptr, e: eb.Editor_Mouse_Event) {
	c := cast(^Inlay_Hints_Controller)data
	if e.event.detail != 2 || c.model == nil do return
	part, ok := inlay_hint_label_part_of_target(e.target)
	if !ok do return
	if e.event.browser_event != nil do dom.prevent_default(e.event.browser_event)
	i := p2_new(Insertion)
	i^ = {c.services, c.editor, inlay_hint_item_retain(part.item), c.model, ec.text_model_get_version_id(c.model)}
	resolving := inlay_hint_item_resolve(c.services, part.item, nil)
	base.promise_then(resolving, i, proc(data: rawptr, _: struct{}, _: base.Error) {
		self := cast(^Insertion)data
		defer insertion_destroy(self)
		if len(self.item.hint.text_edits) == 0 || !p2_editor_is_alive(self.services, self.editor) do return
		// The edits are for the text that was clicked.
		model := eb.code_editor_get_model(self.editor)
		if model == nil || model != self.model || ec.text_model_get_version_id(model) != self.version do return
		edits := make([]ec.Identified_Single_Edit_Operation, len(self.item.hint.text_edits), context.temp_allocator)
		for edit, n in self.item.hint.text_edits do edits[n] = {operation = ec.edit_operation_replace(edit.range, edit.text)}
		eb.code_editor_execute_edits(self.editor, "inlayHint.default", edits)
		if c := inlay_hints_controller_get(self.editor); c != nil && c.model != nil do base.run_once_scheduler_schedule(&c.scheduler, 0)
	}, insertion_destroy)
	base.promise_release(resolving)
}

// ---- cache ----

@(private = "file")
cache_hints_for_fast_restore :: proc(c: ^Inlay_Hints_Controller) {
	// After a change of the model its decorations are gone
	if c.model == nil || eb.code_editor_get_model(c.editor) != c.model do return
	base.lru_cache_set(&c.cache.entries, cache_key(c.model, p2_heap()), copy_hints_with_current_anchor(c))
}

// The hints, but with an anchor that reflects "updates" that happened after receiving them, e.g. adding new lines before a hint. Free
// with items_destroy.
@(private = "file")
copy_hints_with_current_anchor :: proc(c: ^Inlay_Hints_Controller) -> []^Inlay_Hint_Item {
	result := make([dynamic]^Inlay_Hint_Item, p2_heap())
	seen: map[^Inlay_Hint_Item]struct{}
	seen.allocator = context.temp_allocator
	cursor: base.Js_Map_Cursor
	for id, info in base.js_map_next(&c.metadata, &cursor) {
		// A hint can be rendered as multiple decorations, but they all use the same range.
		item := info.part.item
		if item in seen do continue
		// Update the range with whatever the editor has tweaked it to
		range, ok := ec.text_model_get_decoration_range(c.model, id)
		if !ok do continue
		seen[item] = {}
		append(&result, inlay_hint_item_with_anchor(item, {range, item.anchor.direction}))
	}
	shrink(&result)
	return result[:]
}

// ---- rendering ----

// The parts of old decorations are still used by the event that is being handled.
@(private = "file")
info_destroy_later :: proc(info: ^Render_Info) {
	base.dispose(&info.class_name_ref.reference)
	base.set_timeout(0, info, proc(data: rawptr) {
		self := cast(^Render_Info)data
		inlay_hint_item_release(self.part.item)
		p2_delete(self.id)
		free(self, p2_heap())
	})
}

@(private = "file")
remove_all_decorations :: proc(c: ^Inlay_Hints_Controller) {
	eb.code_editor_remove_decorations(c.editor, base.js_map_keys(&c.metadata, context.temp_allocator))
	infos := base.js_map_values(&c.metadata, context.temp_allocator)
	base.js_map_clear(&c.metadata)
	for info in infos do info_destroy_later(info)
}

@(private = "file")
Layout_Info :: struct {
	font_size, editor_font_size: f64,
	font_family:                 string,
	padding, is_uniform:         bool,
}

@(private = "file")
get_layout_info :: proc(c: ^Inlay_Hints_Controller) -> Layout_Info {
	options := eb.code_editor_get_options(c.editor)
	hints := options.inlay_hints
	font_size, editor_font_size := f64(hints.font_size), f64(options.font_size)
	if font_size < 5 || font_size > editor_font_size do font_size = editor_font_size
	font_family := hints.font_family if hints.font_family != "" else options.font_family
	return {font_size, editor_font_size, font_family, hints.padding, !hints.padding && font_family == options.font_family && font_size == editor_font_size}
}

// New decorations while they are collected. Everything but the infos is temporary.
@(private = "file")
Update :: struct {
	controller:  ^Inlay_Hints_Controller,
	old_ids:     []string,
	infos:       [dynamic]^Render_Info,
	decorations: [dynamic]ec.Model_Delta_Decoration,
}

@(private = "file")
add_injected_text :: proc(
	u: ^Update, item: ^Inlay_Hint_Item, css: eb.Css_Properties, content: string16, cursor_stops: ec.Injected_Text_Cursor_Stops,
	label_part := -1, is_white_space := false, width_in_em: Maybe(f64) = nil,
) {
	c := u.controller
	info := p2_new(Render_Info)
	info.part = {inlay_hint_item_retain(item), label_part}
	{
		context.allocator = p2_heap()
		info.class_name_ref = eb.dynamic_css_rules_create_class_name_ref(&c.rules, css)
	}
	options := new(ec.Model_Decoration_Options, context.temp_allocator)
	options^ = {
		description              = "InlayHint",
		show_if_collapsed        = ec.range_is_empty(item.anchor.range), // "original" range is empty
		collapse_on_replace_edit = !ec.range_is_empty(item.anchor.range),
		stickiness               = .Always_Grows_When_Typing_At_Edges,
	}
	if c.render_mode == .Normal {
		text := new(ec.Injected_Text_Options, context.temp_allocator)
		text^ = {
			content                                  = content,
			inline_class_name                        = info.class_name_ref.class_name,
			inline_class_name_affects_letter_spacing = true,
			cursor_stops                             = cursor_stops,
			width_in_em                              = width_in_em,
		}
		if label_part >= 0 do text.attached_data = any{data = &info.part, id = typeid_of(Rendered_Inlay_Hint_Label_Part)}
		if item.anchor.direction == .Before do options.before = text
		else do options.after = text
		if !is_white_space do info.fixed_length = len(content)
	}
	append(&u.infos, info)
	append(&u.decorations, ec.Model_Delta_Decoration{item.anchor.range, options})
}

@(private = "file")
add_injected_white_space :: proc(u: ^Update, item: ^Inlay_Hint_Item, layout: Layout_Info, is_last: bool) {
	width := math.trunc(layout.font_size / 3)
	add_injected_text(u, item, {width = px(width), display = "inline-block"}, "", .Right if is_last else .None, is_white_space = true, width_in_em = width / layout.editor_font_size)
}

@(private = "file")
px :: proc(n: f64) -> string {return fmt.tprintf("%vpx", n)}

// Prevents the view from potentially visible white space, and from line breaks.
@(private = "file")
fix_space :: proc(text: []u16, with_ellipsis: bool) -> string16 {
	result := make([]u16, len(text) + (1 if with_ellipsis else 0), context.temp_allocator)
	for unit, i in text do switch unit {
	case ' ', '\t', '\n', '\r': result[i] = 0xA0
	case: result[i] = unit
	}
	if with_ellipsis do result[len(text)] = 0x2026
	return string16(result)
}

// Which hints before the cursor have to keep how many characters, so that the cursor does not jump back and forth while typing.
@(private = "file")
collect_fixed_lengths :: proc(c: ^Inlay_Hints_Controller, ranges: []ec.Range, items: []^Inlay_Hint_Item) -> (result: map[^Inlay_Hint_Item]int) {
	result.allocator = context.temp_allocator
	position, ok := c.cursor_position.?
	if !ok || time.duration_milliseconds(time.tick_since(c.cursor_since)) >= c.cursor_delay do return
	is_affected := false
	for range in ranges do if ec.range_contains_position(range, position) do is_affected = true
	if !is_affected do return
	c.cursor_position = nil

	// Collect inlay hints that are on the same line and before the cursor. Those "old" hints define fixed lengths.
	old_items := make([dynamic]^Inlay_Hint_Item, context.temp_allocator)
	lengths := make([dynamic]int, context.temp_allocator)
	if position.line_number <= ec.text_model_get_line_count(c.model) do for decoration in eb.code_editor_get_line_decorations(c.editor, position.line_number, context.temp_allocator) {
		info, is_hint := base.js_map_get(&c.metadata, decoration.id)
		if !is_hint || decoration.range.start_column > position.column || info.fixed_length == 0 do continue
		index, found := slice.linear_search(old_items[:], info.part.item)
		if found {
			lengths[index] += info.fixed_length
		} else {
			append(&old_items, info.part.item)
			append(&lengths, info.fixed_length)
		}
	}

	// Match them up with the new items on the cursor line and before the cursor. New ones without an old one shrink to an ellipsis; the
	// lengths of old ones without a new one get lost, as in upstream.
	n := 0
	for item in items do if item.anchor.range.start_line_number == position.line_number && item.anchor.range.end_column <= position.column {
		result[item] = lengths[n] if n < len(lengths) else 0
		n += 1
	}
	return
}

@(private = "file")
get_colors_of :: proc(kind: ec.Inlay_Hint_Kind) -> (foreground, background: base.Theme_Color) {
	switch kind {
	case .Parameter: return {id = platform.EDITOR_INLAY_HINT_PARAMETER_FOREGROUND}, {id = platform.EDITOR_INLAY_HINT_PARAMETER_BACKGROUND}
	case .Type: return {id = platform.EDITOR_INLAY_HINT_TYPE_FOREGROUND}, {id = platform.EDITOR_INLAY_HINT_TYPE_BACKGROUND}
	case .Unknown:
	}
	return {id = platform.EDITOR_INLAY_HINT_FOREGROUND}, {id = platform.EDITOR_INLAY_HINT_BACKGROUND}
}

// Replaces the hints in `ranges` with `items`.
@(private = "file")
update_decorators :: proc(c: ^Inlay_Hints_Controller, ranges: []ec.Range, items: []^Inlay_Hint_Item) {
	if c.model == nil do return
	fixed_lengths := collect_fixed_lengths(c, ranges, items)
	layout := get_layout_info(c)
	max_length := eb.code_editor_get_options(c.editor).inlay_hints.maximum_length
	dom.style_set_property(eb.code_editor_get_container_dom_node(c.editor), FONT_FAMILY_VAR, layout.font_family)

	u := Update{controller = c}
	u.infos.allocator, u.decorations.allocator = context.temp_allocator, context.temp_allocator
	line, line_length := 0, 0
	for item in items {
		if line != item.anchor.range.start_line_number do line, line_length = item.anchor.range.start_line_number, 0
		if max_length != 0 && line_length > max_length do continue

		// White space leading the actual label
		if item.hint.padding_left do add_injected_white_space(&u, item, layout, false)

		// The label with its parts
		single: [1]ec.Inlay_Hint_Label_Part
		parts: []ec.Inlay_Hint_Label_Part
		switch label in item.hint.label {
		case string16:
			single[0].label = label
			parts = single[:]
		case []ec.Inlay_Hint_Label_Part: parts = label
		}
		fixed_length, has_fixed_length := fixed_lengths[item]
		item_length := 0
		foreground, background := get_colors_of(item.hint.kind)

		for part, i in parts {
			is_first, is_last := i == 0, i == len(parts) - 1
			css := eb.Css_Properties {
				font_size        = px(layout.font_size),
				font_family      = "var(" + FONT_FAMILY_VAR + "), " + ec.EDITOR_FONT_DEFAULT_FAMILY,
				vertical_align   = "baseline" if layout.is_uniform else "middle",
				unicode_bidi     = "isolate",
				color            = foreground,
				background_color = background,
			}
			if len(item.hint.text_edits) > 0 do css.cursor = "default"
			if (part.command != nil || part.location != nil) && c.active.item == item && c.active.index == i {
				// Active link!
				css.text_decoration = "underline"
				if c.active_is_trigger {
					css.color = base.Theme_Color{id = platform.EDITOR_ACTIVE_LINK_FOREGROUND}
					css.cursor = "pointer"
				}
			}

			label := transmute([]u16)part.label
			line_length += len(label)
			too_long := false
			if over := line_length - max_length; max_length != 0 && over > 0 {
				label = label[:max(len(label) - over, 0)]
				too_long = true
			}
			item_length += len(label) + (1 if too_long else 0)
			if over := item_length - fixed_length; has_fixed_length && over >= 0 {
				// Longer than the fixed length, trim. An ellipsis that is there already is the first to go.
				item_length -= over
				label = label[:clamp(len(label) + (1 if too_long else 0) - (1 + over), 0, len(label))]
				too_long = true
			}

			if layout.padding {
				side, radius := px(math.trunc(max(1, layout.font_size / 4))), px(math.trunc(layout.font_size / 4))
				if is_first && (is_last || too_long) { // only element
					css.padding = fmt.tprintf("1px %s", side)
					css.border_radius = radius
				} else if is_first { // first element
					css.padding = fmt.tprintf("1px 0 1px %s", side)
					css.border_radius = fmt.tprintf("%s 0 0 %s", radius, radius)
				} else if is_last || too_long { // last element
					css.padding = fmt.tprintf("1px %s 1px 0", side)
					css.border_radius = fmt.tprintf("0 %s %s 0", radius, radius)
				} else {
					css.padding = "1px 0 1px 0"
				}
			}
			add_injected_text(&u, item, css, fix_space(label, too_long), .Right if is_last && !item.hint.padding_right else .None, label_part = i)
			if too_long do break
		}

		if has_fixed_length && item_length < fixed_length {
			// Shorter than the fixed length, pad
			pad := make([]u16, fixed_length - item_length, context.temp_allocator)
			slice.fill(pad, 0x200A)
			add_injected_text(&u, item, {}, string16(pad), .None)
		}

		// White space trailing the actual label
		if item.hint.padding_right do add_injected_white_space(&u, item, layout, true)

		if len(u.infos) > MAX_DECORATORS do break
	}

	// Collect all decorations that are affected by the ranges and only update those
	old_ids := make([dynamic]string, context.temp_allocator)
	old_infos := make([dynamic]^Render_Info, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for id, info in base.js_map_next(&c.metadata, &cursor) {
		range, ok := ec.text_model_get_decoration_range(c.model, id)
		if !ok do continue
		for r in ranges do if ec.range_contains_range(r, range) {
			append(&old_ids, id)
			append(&old_infos, info)
			break
		}
	}
	for id in old_ids do base.js_map_delete(&c.metadata, id)
	u.old_ids = old_ids[:]

	scroll_state := eb.stable_editor_scroll_state_capture(c.editor)
	eb.code_editor_change_decorations(c.editor, &u, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		self := cast(^Update)data
		context.allocator = p2_heap()
		ids := accessor.delta_decorations(accessor.data, self.old_ids, self.decorations[:])
		defer delete(ids)
		for id, i in ids {
			info := self.infos[i]
			info.id = p2_clone(id)
			base.js_map_set(&self.controller.metadata, info.id, info)
		}
	})
	eb.stable_editor_scroll_state_restore(scroll_state, c.editor)
	for info in old_infos do info_destroy_later(info)
}

// ---- accessibility ----

// The hints on a line, borrowed from the controller until it renders again.
inlay_hints_controller_get_hints_for_line :: proc(c: ^Inlay_Hints_Controller, line: int, allocator := context.allocator) -> []^Inlay_Hint_Item {
	result := make([dynamic]^Inlay_Hint_Item, allocator)
	if c.model == nil do return result[:]
	outer: for decoration in eb.code_editor_get_line_decorations(c.editor, line, context.temp_allocator) {
		info, ok := base.js_map_get(&c.metadata, decoration.id)
		if !ok do continue
		for item in result do if item.hint == info.part.item.hint do continue outer
		append(&result, info.part.item)
	}
	return result[:]
}

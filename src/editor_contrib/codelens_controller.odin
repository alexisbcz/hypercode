// Ported from vscode/src/vs/editor/contrib/codelens/browser/codelensController.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:math"
import "core:time"
import "hc:base"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

CODE_LENS_CONTRIBUTION_ID :: "css.editor.codeLens"

Code_Lens_Contribution :: struct {
	editor:            ^eb.Code_Editor,
	features:          ^ec.Language_Features_Service,
	cache:             ^Code_Lens_Cache,
	provide_debounce:  ^ec.Feature_Debounce_Information, // nil without the service
	resolve_debounce:  ^ec.Feature_Debounce_Information,
	disposables:       base.Disposable_Store,
	local:             base.Disposable_Store, // for the current model
	lenses:            [dynamic]^Code_Lens_Widget, // by line
	provide_scheduler: base.Run_Once_Scheduler,
	resolve_scheduler: base.Run_Once_Scheduler,
	cache_timeout:     base.Timeout_Timer,
	model_changed:     bool, // the decorations of the lenses went away with their model
	getting:           ^base.Promise(^Code_Lens_Model),
	getting_listener:  base.Disposable,
	getting_start:     time.Tick,
	current:           ^Code_Lens_Model, // retained
	resolving:         ^Resolve_Request, // the last one, until it is done
}

code_lens_contribution_get :: proc(editor: ^eb.Code_Editor) -> ^Code_Lens_Contribution {
	return cast(^Code_Lens_Contribution)eb.code_editor_get_contribution(editor, CODE_LENS_CONTRIBUTION_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := p2_new(Code_Lens_Contribution)
	c.editor, c.features, c.cache = editor, p2_features(editor.services), code_lens_cache_get_service(editor.services)
	c.lenses.allocator = p2_heap()
	delay := 250
	if debounces := platform.services_get(editor.services, ec.Language_Feature_Debounce_Service); debounces != nil {
		c.provide_debounce = ec.language_feature_debounce_service_for(debounces, &c.features.code_lens_provider, "CodeLensProvide", min = 250)
		c.resolve_debounce = ec.language_feature_debounce_service_for(debounces, &c.features.code_lens_provider, "CodeLensResolve", min = 250, key = "resolve")
		delay = ec.feature_debounce_information_default(c.resolve_debounce)
	}
	base.run_once_scheduler_init(&c.resolve_scheduler, c, proc(data: rawptr) {resolve_in_viewport(cast(^Code_Lens_Contribution)data)}, f64(delay))
	base.run_once_scheduler_init(&c.provide_scheduler, c, proc(data: rawptr) {provide(cast(^Code_Lens_Contribution)data)}, 250)

	p2_listen(&c.disposables, &editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {
		self := cast(^Code_Lens_Contribution)data
		self.model_changed = true
		on_model_change(self)
	})
	p2_listen(&c.disposables, &editor.on_did_change_model_language, c, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {on_model_change(cast(^Code_Lens_Contribution)data)})
	p2_listen(&c.disposables, &editor.on_did_change_configuration, c, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		self := cast(^Code_Lens_Contribution)data
		if e.values[.Font_Info] || e.values[.Code_Lens_Font_Size] || e.values[.Code_Lens_Font_Family] do update_lens_style(self)
		if e.values[.Code_Lens] do on_model_change(self)
	})
	p2_listen(&c.disposables, &c.features.code_lens_provider.on_did_change, c, proc(data: rawptr, _: int) {on_model_change(cast(^Code_Lens_Contribution)data)})
	on_model_change(c)
	update_lens_style(c)
	return {data = c, dispose = proc(data: rawptr) {
		self := cast(^Code_Lens_Contribution)data
		local_dispose(self)
		base.store_destroy(&self.local)
		base.store_destroy(&self.disposables)
		base.run_once_scheduler_destroy(&self.provide_scheduler)
		base.run_once_scheduler_destroy(&self.resolve_scheduler)
		base.timeout_timer_destroy(&self.cache_timeout)
		delete(self.lenses)
		p2_free_later(self)
	}}
}

// ---- style ----

@(private = "file")
get_layout_info :: proc(c: ^Code_Lens_Contribution) -> (height, font_size: f64) {
	options := eb.code_editor_get_options(c.editor)
	line_height_factor := max(1.3, f64(options.line_height) / f64(options.font_info.font_size))
	font_size = f64(options.code_lens_font_size)
	if font_size < 5 do font_size = math.trunc(f64(options.font_info.font_size) * 0.9)
	return math.trunc(font_size * line_height_factor), font_size
}

@(private = "file")
update_lens_style :: proc(c: ^Code_Lens_Contribution) {
	height, font_size := get_layout_info(c)
	options := eb.code_editor_get_options(c.editor)
	node := eb.code_editor_get_container_dom_node(c.editor)
	dom.style_set_property(node, "--vscode-editorCodeLens-lineHeight", fmt.tprintf("%vpx", height))
	dom.style_set_property(node, "--vscode-editorCodeLens-fontSize", fmt.tprintf("%vpx", font_size))
	dom.style_set_property(node, "--vscode-editorCodeLens-fontFeatureSettings", options.font_info.font_feature_settings)
	if options.code_lens_font_family != "" {
		dom.style_set_property(node, "--vscode-editorCodeLens-fontFamily", options.code_lens_font_family)
		dom.style_set_property(node, "--vscode-editorCodeLens-fontFamilyDefault", ec.EDITOR_FONT_DEFAULT_FAMILY)
	}
	eb.code_editor_change_view_zones(c.editor, c, proc(data: rawptr, zones: eb.View_Zone_Change_Accessor) {
		self := cast(^Code_Lens_Contribution)data
		h, _ := get_layout_info(self)
		for lens in self.lenses do code_lens_widget_update_height(lens, h, zones)
	})
}

// ---- model ----

@(private = "file")
cancel_getting :: proc(c: ^Code_Lens_Contribution) {
	base.dispose(&c.getting_listener)
	p := c.getting
	c.getting = nil
	if p == nil do return
	base.promise_cancel(p)
	base.promise_release(p)
}

@(private = "file")
local_dispose :: proc(c: ^Code_Lens_Contribution) {
	cancel_getting(c)
	cancel_resolving(c)
	base.store_clear(&c.local)
	base.run_once_scheduler_cancel(&c.provide_scheduler)
	base.run_once_scheduler_cancel(&c.resolve_scheduler)
	base.timeout_timer_cancel(&c.cache_timeout)
	dispose_all_lenses(c)
	code_lens_model_release(c.current)
	c.current = nil
}

@(private = "file")
dispose_all_lenses :: proc(c: ^Code_Lens_Contribution) {
	model_changed := c.model_changed
	c.model_changed = false
	if len(c.lenses) == 0 do return
	if model_changed || eb.code_editor_get_model(c.editor) == nil {
		// Zones and decorations are gone
		for lens in c.lenses do code_lens_widget_dispose(lens, nil, nil)
		clear(&c.lenses)
		return
	}
	scroll_state := eb.stable_editor_scroll_state_capture(c.editor)
	change(c, proc(ch: ^Change, zones: eb.View_Zone_Change_Accessor) {
		for lens in ch.c.lenses do code_lens_widget_dispose(lens, &ch.helper, zones)
		clear(&ch.c.lenses)
	})
	eb.stable_editor_scroll_state_restore(scroll_state, c.editor)
}

// Changes decorations and view zones in one step.
@(private = "file")
Change :: struct {
	c:      ^Code_Lens_Contribution,
	helper: Code_Lens_Helper,
	call:   proc(ch: ^Change, zones: eb.View_Zone_Change_Accessor),
	model:  ^Code_Lens_Model, // to render
}

@(private = "file")
change :: proc(c: ^Code_Lens_Contribution, call: proc(ch: ^Change, zones: eb.View_Zone_Change_Accessor), model: ^Code_Lens_Model = nil) {
	ch := Change{c, code_lens_helper_make(), call, model}
	eb.code_editor_change_decorations(c.editor, &ch, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		self := cast(^Change)data
		eb.code_editor_change_view_zones(self.c.editor, self, proc(data: rawptr, zones: eb.View_Zone_Change_Accessor) {
			self := cast(^Change)data
			self.call(self, zones)
		})
		code_lens_helper_commit(&self.helper, accessor)
	})
}

@(private = "file")
on_model_change :: proc(c: ^Code_Lens_Contribution) {
	local_dispose(c)
	model := eb.code_editor_get_model(c.editor)
	if model == nil || !eb.code_editor_get_options(c.editor).code_lens || ec.text_model_is_too_large_for_tokenization(model) do return

	cached := code_lens_cache_get(c.cache, model)
	if cached != nil do render_symbols(c, cached)
	if !ec.language_feature_registry_has(&c.features.code_lens_provider, model) {
		// No provider yet: the cached lenses expire after 30 seconds
		if cached != nil do base.timeout_timer_cancel_and_set(&c.cache_timeout, c, proc(data: rawptr) {
			self := cast(^Code_Lens_Contribution)data
			current := eb.code_editor_get_model(self.editor)
			if current == nil do return
			code_lens_cache_remove(self.cache, current)
			on_model_change(self)
		}, 30 * 1000)
		return
	}

	for provider in ec.language_feature_registry_all(&c.features.code_lens_provider, model, context.temp_allocator) {
		base.store_add(&c.local, base.event_subscribe(provider.on_did_change, c, proc(data: rawptr, _: ^ec.Code_Lens_Provider) {
			base.run_once_scheduler_schedule(&(^Code_Lens_Contribution)(data).provide_scheduler)
		}))
	}
	c.provide_scheduler.delay = f64(ec.feature_debounce_information_get(c.provide_debounce, model)) if c.provide_debounce != nil else 250

	p2_listen(&c.local, &c.editor.on_did_change_model_content, c, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {on_content_change(cast(^Code_Lens_Contribution)data)})
	p2_listen(&c.local, eb.code_editor_on_did_focus_editor_text(c.editor), c, proc(data: rawptr, _: struct{}) {
		base.run_once_scheduler_schedule(&(^Code_Lens_Contribution)(data).provide_scheduler)
	})
	p2_listen(&c.local, eb.code_editor_on_did_blur_editor_text(c.editor), c, proc(data: rawptr, _: struct{}) {
		base.run_once_scheduler_cancel(&(^Code_Lens_Contribution)(data).provide_scheduler)
	})
	p2_listen(&c.local, &c.editor.on_did_scroll_change, c, proc(data: rawptr, e: ec.Scroll_Event) {
		self := cast(^Code_Lens_Contribution)data
		if e.scroll_top_changed && len(self.lenses) > 0 do resolve_in_viewport_soon(self)
	})
	p2_listen(&c.local, &c.editor.on_did_layout_change, c, proc(data: rawptr, _: ec.Editor_Layout_Info) {resolve_in_viewport_soon(cast(^Code_Lens_Contribution)data)})
	p2_listen(&c.local, &c.editor.on_mouse_down, c, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		self := cast(^Code_Lens_Contribution)data
		target := e.target.element
		if e.target.type != .Content_Widget || target == nil do return
		if dom.atom_string(target.tag) == "span" do target = target.parent
		if target == nil || dom.atom_string(target.tag) != "a" do return
		for lens in self.lenses do if command, ok := code_lens_widget_get_command(lens, target).?; ok {
			p2_run_command(self.editor.services, command)
			return
		}
	})
	base.run_once_scheduler_schedule(&c.provide_scheduler)
}

@(private = "file")
on_content_change :: proc(c: ^Code_Lens_Contribution) {
	change(c, proc(ch: ^Change, zones: eb.View_Zone_Change_Accessor) {
		last_line := -1
		kept := 0
		for lens in ch.c.lenses {
			if line := code_lens_widget_get_line_number(lens); !code_lens_widget_is_valid(lens) || last_line == line {
				// Invalid: the lens collapsed, its range doesn't exist anymore. Lenses should never be on the same line.
				code_lens_widget_dispose(lens, &ch.helper, zones)
			} else {
				code_lens_widget_update(lens, zones)
				last_line = line
				ch.c.lenses[kept] = lens
				kept += 1
			}
		}
		resize(&ch.c.lenses, kept)
	})
	// Ask for all references again
	base.run_once_scheduler_schedule(&c.provide_scheduler)
	// Cancel pending and active resolve requests
	base.run_once_scheduler_cancel(&c.resolve_scheduler)
	cancel_resolving(c)
}

@(private = "file")
provide :: proc(c: ^Code_Lens_Contribution) {
	cancel_getting(c)
	if eb.code_editor_get_model(c.editor) == nil do return
	c.getting_start = time.tick_now()
	c.getting = base.create_cancelable_promise(^Code_Lens_Model, c, proc(data: rawptr, token: base.Cancellation_Token) -> ^base.Promise(^Code_Lens_Model) {
		self := cast(^Code_Lens_Contribution)data
		return get_code_lens_model(&self.features.code_lens_provider, eb.code_editor_get_model(self.editor), token)
	})
	c.getting_listener = base.promise_then(c.getting, c, proc(data: rawptr, result: ^Code_Lens_Model, err: base.Error) {
		self := cast(^Code_Lens_Contribution)data
		self.getting_listener = {}
		model := eb.code_editor_get_model(self.editor)
		if err != nil {
			if !base.is_cancellation_error(err) do base.on_unexpected_error(err)
			return
		}
		if model == nil do return
		// Keep the old one: a listener may ask for it while the lenses change
		old := self.current
		self.current = code_lens_model_retain(result)
		code_lens_cache_put(self.cache, model, result) // reduces flicker
		if self.provide_debounce != nil {
			// Update the moving average
			self.provide_scheduler.delay = f64(ec.feature_debounce_information_update(self.provide_debounce, model, time.duration_milliseconds(time.tick_since(self.getting_start))))
		}
		render_symbols(self, result)
		resolve_in_viewport_soon(self)
		code_lens_model_release(old)
	})
}

// ---- rendering ----

@(private = "file")
render_symbols :: proc(c: ^Code_Lens_Contribution, symbols: ^Code_Lens_Model) {
	if eb.code_editor_get_model(c.editor) == nil || len(symbols.lenses) == 0 && len(c.lenses) == 0 do return
	scroll_state := eb.stable_editor_scroll_state_capture(c.editor)
	change(c, proc(ch: ^Change, zones: eb.View_Zone_Change_Accessor) {
		self := ch.c
		max_line := ec.text_model_get_line_count(eb.code_editor_get_model(self.editor))
		height, _ := get_layout_info(self)
		items := ch.model.lenses
		line_of :: proc(item: ^Code_Lens_Item) -> int {return item.symbol.range.start_line_number}

		index := 0 // in the lenses
		for start := 0; start < len(items); {
			line := line_of(items[start])
			end := start + 1
			for end < len(items) && line_of(items[end]) == line do end += 1
			group := items[start:end]
			start = end
			if line < 1 || line > max_line do continue // invalid

			for index < len(self.lenses) && code_lens_widget_get_line_number(self.lenses[index]) < line {
				code_lens_widget_dispose(self.lenses[index], &ch.helper, zones)
				ordered_remove(&self.lenses, index)
			}
			if index < len(self.lenses) && code_lens_widget_get_line_number(self.lenses[index]) == line {
				code_lens_widget_update_symbols(self.lenses[index], ch.model, group, &ch.helper)
			} else {
				inject_at(&self.lenses, index, code_lens_widget_create(ch.model, group, self.editor, &ch.helper, zones, height, self, proc(owner: rawptr) {
					resolve_in_viewport_soon(cast(^Code_Lens_Contribution)owner)
				}))
			}
			index += 1
		}
		// Delete extra code lenses
		for index < len(self.lenses) do code_lens_widget_dispose(pop(&self.lenses), &ch.helper, zones)
	}, symbols)
	eb.stable_editor_scroll_state_restore(scroll_state, c.editor)
}

// ---- resolving ----

@(private = "file")
Resolve_Request :: struct {
	owner:   ^Code_Lens_Contribution, // nil once it is cancelled
	cts:     ^base.Cancellation_Token_Source,
	start:   time.Tick,
	groups:  []Resolve_Group,
	pending: int,
	done:    ^base.Promise(struct{}),
}

@(private = "file")
Resolve_Group :: struct {
	request:   ^Resolve_Request,
	widget_id: u64,
	model:     ^Code_Lens_Model, // retained
	items:     []Resolve_Item,
	pending:   int,
}

@(private = "file")
Resolve_Item :: struct {
	group:   ^Resolve_Group,
	item:    ^Code_Lens_Item,
	promise: ^base.Promise(Maybe(ec.Code_Lens)), // retained; nil: nothing to resolve
}

@(private = "file")
cancel_resolving :: proc(c: ^Code_Lens_Contribution) {
	r := c.resolving
	c.resolving = nil
	if r == nil do return
	r.owner = nil
	base.promise_reject(r.done, base.cancellation_error())
	base.cancellation_token_source_cancel(r.cts)
}

@(private = "file")
resolve_in_viewport_soon :: proc(c: ^Code_Lens_Contribution) {
	if eb.code_editor_get_model(c.editor) != nil do base.run_once_scheduler_schedule(&c.resolve_scheduler)
}

@(private = "file")
resolve_in_viewport :: proc(c: ^Code_Lens_Contribution) {
	cancel_resolving(c)
	model := eb.code_editor_get_model(c.editor)
	if model == nil do return
	widgets := make([dynamic]^Code_Lens_Widget, context.temp_allocator)
	for lens in c.lenses do if len(code_lens_widget_compute_if_necessary(lens, model)) > 0 do append(&widgets, lens)
	if len(widgets) == 0 do return

	r := p2_new(Resolve_Request)
	r.owner, r.start, r.pending = c, time.tick_now(), 1
	r.cts = base.cancellation_token_source_create()
	r.done = base.promise_create(struct{})
	r.done.handled = true
	r.groups = make([]Resolve_Group, len(widgets), p2_heap())
	c.resolving = r
	for widget, i in widgets {
		g := &r.groups[i]
		g.request, g.widget_id, g.model, g.pending = r, widget.id, code_lens_model_retain(widget.model), 1
		g.items = make([]Resolve_Item, len(widget.items), p2_heap())
		for item, j in widget.items do g.items[j] = {g, item, nil}
	}
	r.pending += len(r.groups)
	for &g in r.groups {
		for &entry in g.items {
			provider := entry.item.provider
			if entry.item.symbol.command != nil || provider == nil || provider.resolve_code_lens == nil || r.owner == nil do continue
			entry.promise = provider.resolve_code_lens(provider.data, model, &entry.item.symbol, base.cancellation_token_source_token(r.cts))
			if entry.promise == nil do continue
			g.pending += 1
			base.promise_then(entry.promise, &entry, proc(data: rawptr, _: Maybe(ec.Code_Lens), err: base.Error) {
				if err != nil && !base.is_cancellation_error(err) do base.on_unexpected_external_error(err)
				group_done((^Resolve_Item)(data).group)
			}, proc(data: rawptr) {group_done((^Resolve_Item)(data).group)})
		}
		group_done(&g)
	}
	request_done(r)
}

@(private = "file")
group_done :: proc(g: ^Resolve_Group) {
	g.pending -= 1
	if g.pending > 0 do return
	r := g.request
	if r.owner != nil {
		symbols := make([]Maybe(ec.Code_Lens), len(g.items), context.temp_allocator)
		for entry, i in g.items {
			if entry.promise == nil do symbols[i] = entry.item.symbol
			else do symbols[i] = entry.promise.value
		}
		for lens in r.owner.lenses do if lens.id == g.widget_id {
			code_lens_widget_update_commands(lens, symbols)
			break
		}
		for entry, i in g.items do if entry.promise != nil {
			if symbol, ok := symbols[i].?; ok && symbol.command != nil do code_lens_item_set_command(entry.item, symbol.command)
		}
	}
	request_done(r)
}

@(private = "file")
request_done :: proc(r: ^Resolve_Request) {
	r.pending -= 1
	if r.pending > 0 do return
	if c := r.owner; c != nil {
		c.resolving = nil
		if model := eb.code_editor_get_model(c.editor); model != nil {
			if c.resolve_debounce != nil {
				// Update the moving average
				c.resolve_scheduler.delay = f64(ec.feature_debounce_information_update(c.resolve_debounce, model, time.duration_milliseconds(time.tick_since(r.start))))
			}
			if c.current != nil do code_lens_cache_put(c.cache, model, c.current) // with the new commands
		}
		base.promise_resolve(r.done, struct{}{})
	}
	base.promise_release(r.done)
	base.cancellation_token_source_destroy(r.cts)
	for g in r.groups {
		for entry in g.items do if entry.promise != nil do base.promise_release(entry.promise)
		delete(g.items, p2_heap())
		code_lens_model_release(g.model)
	}
	delete(r.groups, p2_heap())
	p2_free_later(r)
}

// ---- action ----

@(private = "file")
Show_Lenses :: struct {
	services: ^platform.Services,
	editor:   ^eb.Code_Editor,
	line:     int,
	model:    ^Code_Lens_Model, // retained while the user picks
}

@(private = "file")
show_lenses_destroy :: proc(data: rawptr) {
	s := cast(^Show_Lenses)data
	code_lens_model_release(s.model)
	free(s, p2_heap())
}

@(private = "file")
show_lenses :: proc(_: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	c := code_lens_contribution_get(editor)
	selection, ok := eb.code_editor_get_selection(editor).?
	if c == nil || !ok do return nil
	s := p2_new(Show_Lenses)
	s.services, s.editor, s.line = services, editor, selection.position_line_number
	if c.getting == nil {
		wait_for_commands(s)
		return nil
	}
	base.promise_then(c.getting, s, proc(data: rawptr, _: ^Code_Lens_Model, err: base.Error) {
		self := cast(^Show_Lenses)data
		if err != nil || !p2_editor_is_alive(self.services, self.editor) do show_lenses_destroy(self)
		else do wait_for_commands(self)
	}, show_lenses_destroy)
	return nil
}

@(private = "file")
wait_for_commands :: proc(s: ^Show_Lenses) {
	c := code_lens_contribution_get(s.editor)
	if c == nil {
		show_lenses_destroy(s)
		return
	}
	if c.resolving == nil {
		pick_lens(s)
		return
	}
	base.promise_then(c.resolving.done, s, proc(data: rawptr, _: struct{}, err: base.Error) {
		self := cast(^Show_Lenses)data
		if err != nil || !p2_editor_is_alive(self.services, self.editor) do show_lenses_destroy(self)
		else do pick_lens(self)
	}, show_lenses_destroy)
}

@(private = "file")
pick_lens :: proc(s: ^Show_Lenses) {
	c := code_lens_contribution_get(s.editor)
	quick_input := platform.services_get(s.services, pui.Quick_Input_Service)
	if c == nil || c.current == nil || quick_input == nil {
		show_lenses_destroy(s)
		return
	}
	s.model = code_lens_model_retain(c.current)
	items := make([dynamic]^pui.Quick_Pick_Item, p2_heap())
	for lens in s.model.lenses {
		command, ok := lens.symbol.command.?
		if !ok || lens.symbol.range.start_line_number != s.line do continue
		item := p2_new(pui.Quick_Pick_Item)
		item.label = p2_utf16(command.title, p2_heap())
		item.data = lens
		append(&items, item)
	}
	if len(items) == 0 { 	// We dont want an empty picker
		delete(items)
		show_lenses_destroy(s)
		return
	}
	shrink(&items)
	picks := base.promise_resolved(items[:], proc(value: []^pui.Quick_Pick_Item) {
		for item in value {
			base.text_delete_utf16(item.label, p2_heap())
			free(item, p2_heap())
		}
		delete(value, p2_heap())
	})
	picking := pui.quick_input_service_pick(quick_input, picks, {placeholder = "Select a command"})
	base.promise_release(picks)
	base.promise_then(picking, s, proc(data: rawptr, result: pui.Quick_Pick_Result, err: base.Error) {
		self := cast(^Show_Lenses)data
		if err != nil do base.on_unexpected_error(err)
		else if len(result.items) > 0 {
			if command, ok := (^Code_Lens_Item)(result.items[0].data).symbol.command.?; ok do p2_run_command(self.services, command)
		}
		show_lenses_destroy(self)
	}, show_lenses_destroy)
	base.promise_release(picking)
}

@(private)
register_codelens :: proc() {
	register_execute_code_lens_provider()
	eb.register_editor_contribution(CODE_LENS_CONTRIBUTION_ID, create, .After_First_Render)
	eb.register_editor_action({
		id           = "codelens.showLensesInCurrentLine",
		label        = "Show CodeLens Commands for Current Line",
		precondition = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HAS_CODE_LENS_PROVIDER),
	}, nil, show_lenses)
}

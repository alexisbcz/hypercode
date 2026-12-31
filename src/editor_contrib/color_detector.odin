// Ported from vscode/src/vs/editor/contrib/colorPicker/browser/colorDetector.ts and hoverColorPicker/hoverColorPicker.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:strings"
import "core:time"
import "hc:base"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

COLOR_DETECTOR_ID :: "editor.contrib.colorDetector"

// Its address marks the injected text of the swatches.
@(private = "file")
color_decoration_injected_text_marker: int

Color_Detector :: struct {
	editor:              ^eb.Code_Editor,
	features:            ^ec.Language_Features_Service,
	store:               base.Disposable_Store,
	local:               base.Disposable_Store,
	timer:               base.Timeout_Timer,
	debounce:            ^ec.Feature_Debounce_Information, // nil without the service
	compute:             ^base.Promise([]Color_Data),
	compute_listener:    base.Disposable,
	compute_start:       time.Tick,
	decoration_ids:      []string, // one per color; the ids belong to the model
	color_datas:         []Color_Data,
	color_decorators:    eb.Editor_Decorations_Collection,
	is_enabled:          bool,
	default_enablement:  ec.Default_Color_Decorators,
	rules:               eb.Dynamic_Css_Rules,
	class_refs:          base.Disposable_Store,
	limit_reporter:      Decorator_Limit_Reporter,
	has_size_properties: bool,
}

// `limited`: the highest number of decorations, if there are more.
Decorator_Limit_Reporter :: struct {
	on_did_change: base.Emitter(struct{}),
	computed:      int,
	limited:       Maybe(int),
}

@(private = "file")
INNER_WIDTH_IN_EM :: 0.8

@(private = "file")
MARGIN_IN_EM :: 0.2

color_detector_get :: proc(editor: ^eb.Code_Editor) -> ^Color_Detector {
	return cast(^Color_Detector)eb.code_editor_get_contribution(editor, COLOR_DETECTOR_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	default_color_provider_ensure(editor.services)
	d := p2_new(Color_Detector)
	d.editor, d.features = editor, p2_features(editor.services)
	d.color_decorators = {editor = editor}
	{
		context.allocator = p2_heap()
		eb.dynamic_css_rules_init(&d.rules, eb.code_editor_get_container_dom_node(editor))
	}
	if debounces := platform.services_get(editor.services, ec.Language_Feature_Debounce_Service); debounces != nil {
		d.debounce = ec.language_feature_debounce_service_for(debounces, &d.features.color_provider, "Document Colors", min = 1000)
	}
	p2_listen(&d.store, &editor.on_did_change_model, d, proc(data: rawptr, _: ec.Model_Changed_Event) {
		self := cast(^Color_Detector)data
		// The decorations went away with their model
		forget_decorations(self)
		self.is_enabled = is_enabled(self)
		update_colors(self)
	})
	p2_listen(&d.store, &editor.on_did_change_model_language, d, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {update_colors(cast(^Color_Detector)data)})
	p2_listen(&d.store, &d.features.color_provider.on_did_change, d, proc(data: rawptr, _: int) {update_colors(cast(^Color_Detector)data)})
	p2_listen(&d.store, &editor.on_did_change_configuration, d, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		self := cast(^Color_Detector)data
		was_enabled := self.is_enabled
		self.is_enabled = is_enabled(self)
		self.default_enablement = eb.code_editor_get_options(self.editor).default_color_decorators
		if was_enabled == self.is_enabled && !e.values[.Color_Decorators_Limit] && !e.values[.Default_Color_Decorators] do return
		if self.is_enabled do update_colors(self)
		else do remove_all_decorations(self)
	})
	d.is_enabled = is_enabled(d)
	d.default_enablement = eb.code_editor_get_options(editor).default_color_decorators
	update_colors(d)
	return {data = d, dispose = proc(data: rawptr) {
		self := cast(^Color_Detector)data
		stop(self)
		remove_all_decorations(self)
		base.store_destroy(&self.store)
		base.store_destroy(&self.local)
		base.timeout_timer_destroy(&self.timer)
		eb.code_editor_decorations_collection_destroy(&self.color_decorators)
		base.store_destroy(&self.class_refs)
		{
			context.allocator = p2_heap()
			eb.dynamic_css_rules_destroy(&self.rules)
		}
		if self.has_size_properties {
			node := eb.code_editor_get_container_dom_node(self.editor)
			dom.style_set_property(node, "--vscode-colorPicker-colorDecoratorWidth", "")
			dom.style_set_property(node, "--vscode-colorPicker-colorDecoratorMargin", "")
		}
		base.emitter_destroy(&self.limit_reporter.on_did_change)
		p2_free_later(self)
	}}
}

@(private = "file")
is_enabled :: proc(d: ^Color_Detector) -> bool {
	model := eb.code_editor_get_model(d.editor)
	if model == nil do return false
	// Handle the deprecated setting [language].colorDecorators.enable
	key := strings.concatenate({ec.text_model_get_language_id(model), ".colorDecorators.enable"}, context.temp_allocator)
	if enable, ok := platform.configuration_service_get_value(d.editor.services.configuration, key).(bool); ok && !enable do return false
	return eb.code_editor_get_options(d.editor).color_decorators
}

@(private = "file")
update_colors :: proc(d: ^Color_Detector) {
	stop(d)
	if !d.is_enabled {
		remove_all_decorations(d)
		return
	}
	model := eb.code_editor_get_model(d.editor)
	if model == nil || !ec.language_feature_registry_has(&d.features.color_provider, model) do return
	p2_listen(&d.local, &d.editor.on_did_change_model_content, d, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		self := cast(^Color_Detector)data
		current := eb.code_editor_get_model(self.editor)
		if current == nil do return
		delay := ec.feature_debounce_information_get(self.debounce, current) if self.debounce != nil else 1000
		base.timeout_timer_set_if_not_set(&self.timer, self, proc(data: rawptr) {begin_compute(cast(^Color_Detector)data)}, f64(delay))
	})
	begin_compute(d)
}

@(private = "file")
cancel_compute :: proc(d: ^Color_Detector) {
	base.dispose(&d.compute_listener)
	p := d.compute
	d.compute = nil
	if p == nil do return
	base.promise_cancel(p)
	base.promise_release(p)
}

@(private = "file")
begin_compute :: proc(d: ^Color_Detector) {
	cancel_compute(d)
	if eb.code_editor_get_model(d.editor) == nil do return
	d.compute_start = time.tick_now()
	d.compute = base.create_cancelable_promise([]Color_Data, d, proc(data: rawptr, token: base.Cancellation_Token) -> ^base.Promise([]Color_Data) {
		self := cast(^Color_Detector)data
		return get_colors(&self.features.color_provider, eb.code_editor_get_model(self.editor), token, self.default_enablement)
	})
	d.compute_listener = base.promise_then(d.compute, d, proc(data: rawptr, colors: []Color_Data, err: base.Error) {
		self := cast(^Color_Detector)data
		self.compute_listener = {}
		p := self.compute
		self.compute = nil
		if err != nil {
			if !base.is_cancellation_error(err) do base.on_unexpected_error(err)
		} else {
			if model := eb.code_editor_get_model(self.editor); model != nil && self.debounce != nil {
				ec.feature_debounce_information_update(self.debounce, model, time.duration_milliseconds(time.tick_since(self.compute_start)))
			}
			update_decorations(self, colors)
			update_color_decorators(self, colors)
		}
		base.promise_release(p)
	})
}

@(private = "file")
stop :: proc(d: ^Color_Detector) {
	base.timeout_timer_cancel(&d.timer)
	cancel_compute(d)
	base.store_clear(&d.local)
}

// ---- decorations ----

@(private = "file")
decorations_empty := ec.Model_Decoration_Options{description = "empty"}

@(private = "file")
forget_decorations :: proc(d: ^Color_Detector) {
	delete(d.decoration_ids, p2_heap())
	delete(d.color_datas, p2_heap())
	d.decoration_ids, d.color_datas = nil, nil
}

@(private = "file")
update_decorations :: proc(d: ^Color_Detector, colors: []Color_Data) {
	Change :: struct {
		d:           ^Color_Detector,
		decorations: []ec.Model_Delta_Decoration,
	}
	change := Change{d, make([]ec.Model_Delta_Decoration, len(colors), context.temp_allocator)}
	for color, i in colors do change.decorations[i] = {color.info.range, &decorations_empty}
	eb.code_editor_change_decorations(d.editor, &change, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		self := cast(^Change)data
		context.allocator = p2_heap()
		ids := accessor.delta_decorations(accessor.data, self.d.decoration_ids, self.decorations)
		delete(self.d.decoration_ids)
		self.d.decoration_ids = ids
	})
	delete(d.color_datas, p2_heap())
	d.color_datas = make([]Color_Data, len(colors), p2_heap())
	copy(d.color_datas, colors)
}

@(private = "file")
update_color_decorators :: proc(d: ^Color_Detector, colors: []Color_Data) {
	base.store_clear(&d.class_refs)
	limit := eb.code_editor_get_options(d.editor).color_decorators_limit
	decorations := make([]ec.Model_Delta_Decoration, min(limit, len(colors)), context.temp_allocator)
	for &decoration, i in decorations {
		c := color_from_information(colors[i].info).rgba
		ref: eb.Class_Name_Reference
		{
			context.allocator = p2_heap()
			ref = eb.dynamic_css_rules_create_class_name_ref(&d.rules, {background_color = fmt.tprintf("rgba(%d, %d, %d, %v)", c.r, c.g, c.b, c.a)})
		}
		base.store_add(&d.class_refs, ref.reference)
		before := new(ec.Injected_Text_Options, context.temp_allocator)
		before^ = {
			content                                  = base.NO_BREAK_WHITESPACE,
			inline_class_name                        = strings.concatenate({ref.class_name, " colorpicker-color-decoration"}, context.temp_allocator),
			inline_class_name_affects_letter_spacing = true,
			attached_data                            = color_decoration_injected_text_marker,
			width_in_em                              = INNER_WIDTH_IN_EM + 2 * MARGIN_IN_EM,
		}
		options := new(ec.Model_Decoration_Options, context.temp_allocator)
		options^ = {
			description              = "colorDetector",
			// Keep deleted color decorations collapsed when typing until colors are recomputed.
			stickiness               = .Never_Grows_When_Typing_At_Edges,
			collapse_on_replace_edit = true,
			before                   = before,
		}
		decoration = {colors[i].info.range, options}
	}
	limited: Maybe(int)
	if limit < len(colors) do limited = limit
	if r := &d.limit_reporter; r.computed != len(colors) || r.limited != limited {
		r.computed, r.limited = len(colors), limited
		base.fire(&r.on_did_change, struct{}{})
	}
	if len(decorations) > 0 && !d.has_size_properties {
		// Custom properties are inherited, so setting them restyles every line. Only pay for it once there are swatches.
		d.has_size_properties = true
		node := eb.code_editor_get_container_dom_node(d.editor)
		dom.style_set_property(node, "--vscode-colorPicker-colorDecoratorWidth", "0.8em")
		dom.style_set_property(node, "--vscode-colorPicker-colorDecoratorMargin", "0.2em")
	}
	eb.editor_decorations_collection_set(&d.color_decorators, decorations)
}

@(private = "file")
remove_all_decorations :: proc(d: ^Color_Detector) {
	if len(d.decoration_ids) > 0 do eb.code_editor_remove_decorations(d.editor, d.decoration_ids)
	forget_decorations(d)
	eb.editor_decorations_collection_clear(&d.color_decorators)
	base.store_clear(&d.class_refs)
}

color_detector_get_color_data :: proc(d: ^Color_Detector, position: ec.Position) -> Maybe(Color_Data) {
	model := eb.code_editor_get_model(d.editor)
	if model == nil do return nil
	for decoration in ec.text_model_get_decorations_in_range(model, ec.range_from_positions(position), allocator = context.temp_allocator) {
		for id, i in d.decoration_ids do if id == decoration.id do return d.color_datas[i]
	}
	return nil
}

color_detector_is_color_decoration :: proc(d: ^Color_Detector, decoration: ec.Model_Decoration) -> bool {
	return eb.editor_decorations_collection_has(&d.color_decorators, decoration)
}

// ---- mouse ----

is_on_color_decorator :: proc(target: eb.Mouse_Target) -> bool {
	if target.type != .Content_Text do return false
	detail, ok := target.detail.(eb.Mouse_Target_Content_Text_Data)
	if !ok do return false
	injected, has_injected := detail.injected_text.?
	return has_injected && injected.options.attached_data.data == &color_decoration_injected_text_marker
}

// Whether the mouse is on the swatch of the color at `range`.
is_on_color_decorator_of :: proc(target: eb.Mouse_Target, range: ec.Range) -> bool {
	// The swatch is injected text before the color, so its mouse target is the empty range at the start of the color
	target_range, ok := target.range.?
	return ok && is_on_color_decorator(target) && target_range.start_line_number == range.start_line_number && target_range.start_column == range.start_column
}

@(private)
register_color_detector :: proc() {eb.register_editor_contribution(COLOR_DETECTOR_ID, create, .After_First_Render)}

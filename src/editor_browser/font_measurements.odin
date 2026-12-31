// Ported from vscode/src/vs/editor/browser/config/fontMeasurements.ts (MIT)
package editor_browser

import "base:runtime"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

// Measured fonts, per window. The strings of a returned Font_Info stay valid until font_measurements_shutdown.
@(private = "file")
Font_Cache :: struct {
	doc:                                     ^dom.Document,
	values:                                  base.Js_Map(string, ec.Font_Info),
	was_populated_with_restored_values:      bool,
	was_populated_with_current_session_values: bool,
}

@(private = "file")
Font_Measurements :: struct {
	caches:         [dynamic]^Font_Cache,
	strings:        runtime.Arena, // keys and font strings: options refer to them after the cache was cleared
	evict_timer:    base.Timer,
	evict_doc:      ^dom.Document, // nil = the timer is not set
	forget_windows: base.Disposable,
	initialized:    bool,
}

@(private = "file")
measurements: Font_Measurements

font_measurements_on_did_change: base.Emitter(struct{})

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private = "file")
cache_destroy :: proc(cache: ^Font_Cache) {
	base.js_map_destroy(&cache.values)
	free(cache, heap())
}

@(private = "file")
ensure_cache :: proc(doc: ^dom.Document) -> ^Font_Cache {
	m := &measurements
	if !m.initialized {
		m.initialized = true
		m.caches.allocator = heap()
		m.strings.backing_allocator = heap()
		m.forget_windows = base.event_subscribe(ui.on_did_unregister_window(), nil, proc(_: rawptr, doc: ^dom.Document) {
			for cache, i in measurements.caches do if cache.doc == doc {
				cache_destroy(cache)
				unordered_remove(&measurements.caches, i)
				return
			}
		})
	}
	for cache in m.caches do if cache.doc == doc do return cache
	cache := new(Font_Cache, heap())
	cache.doc = doc
	base.js_map_init(&cache.values, heap())
	append(&m.caches, cache)
	return cache
}

@(private = "file")
write_to_cache :: proc(doc: ^dom.Document, item: ec.Bare_Font_Info, value: ec.Font_Info, is_restored: bool) -> ec.Font_Info {
	cache := ensure_cache(doc)
	strings := runtime.arena_allocator(&measurements.strings)
	key, stored := item, value
	stored.bare = ec.bare_font_info_clone(value.bare, strings)
	base.js_map_set(&cache.values, ec.bare_font_info_get_id(&key, strings), stored)
	if is_restored do cache.was_populated_with_restored_values = true
	else do cache.was_populated_with_current_session_values = true

	if !value.is_trusted && measurements.evict_doc == nil {
		// Try reading again after some time
		measurements.evict_doc = doc
		measurements.evict_timer = base.set_timeout(5000, nil, proc(_: rawptr) {
			doc := measurements.evict_doc
			measurements.evict_doc = nil
			evict_untrusted_readings(doc)
		})
	}
	return stored
}

@(private = "file")
evict_untrusted_readings :: proc(doc: ^dom.Document) {
	// The window may have closed, or the cache was cleared while waiting.
	for cache in measurements.caches do if cache.doc == doc {
		something_removed := false
		for key in base.js_map_keys(&cache.values, context.temp_allocator) {
			if (base.js_map_get(&cache.values, key) or_else ec.Font_Info{}).is_trusted do continue
			base.js_map_delete(&cache.values, key)
			something_removed = true
		}
		if something_removed do base.fire(&font_measurements_on_did_change, struct{}{})
		return
	}
}

// Forgets everything and triggers a change event, so that all editors measure again.
font_measurements_clear_all_font_infos :: proc() {
	for cache in measurements.caches do cache_destroy(cache)
	clear(&measurements.caches)
	base.fire(&font_measurements_on_did_change, struct{}{})
}

// After all editors are gone.
font_measurements_shutdown :: proc() {
	m := &measurements
	if m.evict_doc != nil do base.clear_timeout(m.evict_timer)
	base.dispose(&m.forget_windows)
	for cache in m.caches do cache_destroy(cache)
	delete(m.caches)
	runtime.arena_destroy(&m.strings)
	base.emitter_destroy(&font_measurements_on_did_change)
	m^ = {}
}

// The trusted readings as JSON values, owned by the caller. ok is false when the cache only has restored readings: then keep what
// was saved before.
font_measurements_serialize_font_info :: proc(doc: ^dom.Document, allocator := context.allocator) -> (result: base.Js_Value, ok: bool) {
	cache := ensure_cache(doc)
	if cache.was_populated_with_restored_values && !cache.was_populated_with_current_session_values do return nil, false
	list := base.js_array_create(allocator)
	cursor: base.Js_Map_Cursor
	for _, info in base.js_map_next(&cache.values, &cursor) {
		if !info.is_trusted do continue
		o := base.js_object_create(allocator)
		base.js_object_set(o, "version", f64(info.version))
		base.js_object_set(o, "pixelRatio", info.pixel_ratio)
		base.js_object_set(o, "fontFamily", base.js_string(info.font_family, allocator))
		base.js_object_set(o, "fontWeight", base.js_string(info.font_weight, allocator))
		base.js_object_set(o, "fontSize", info.font_size)
		base.js_object_set(o, "fontFeatureSettings", base.js_string(info.font_feature_settings, allocator))
		base.js_object_set(o, "fontVariationSettings", base.js_string(info.font_variation_settings, allocator))
		base.js_object_set(o, "lineHeight", f64(info.line_height))
		base.js_object_set(o, "letterSpacing", info.letter_spacing)
		base.js_object_set(o, "isMonospace", info.is_monospace)
		base.js_object_set(o, "typicalHalfwidthCharacterWidth", info.typical_halfwidth_character_width)
		base.js_object_set(o, "typicalFullwidthCharacterWidth", info.typical_fullwidth_character_width)
		base.js_object_set(o, "canUseHalfwidthRightwardsArrow", info.can_use_halfwidth_rightwards_arrow)
		base.js_object_set(o, "spaceWidth", info.space_width)
		base.js_object_set(o, "middotWidth", info.middot_width)
		base.js_object_set(o, "wsmiddotWidth", info.wsmiddot_width)
		base.js_object_set(o, "maxDigitWidth", info.max_digit_width)
		append(&list.items, base.Js_Value(o))
	}
	return list, true
}

// Takes what font_measurements_serialize_font_info gave. The readings are not trusted, as a font might have been installed since:
// they are measured again after some time.
font_measurements_restore_font_info :: proc(doc: ^dom.Document, saved_font_infos: base.Js_Value) {
	list, is_list := saved_font_infos.(^base.Js_Array)
	if !is_list do return
	number :: proc(o: ^base.Js_Object, key: string) -> f64 {return base.js_object_get(o, key).(f64) or_else 0}
	text :: proc(o: ^base.Js_Object, key: string) -> string {return base.js_object_get(o, key).(string) or_else ""}
	flag :: proc(o: ^base.Js_Object, key: string) -> bool {return base.js_object_get(o, key).(bool) or_else false}
	for item in list.items {
		o, is_object := item.(^base.Js_Object)
		if !is_object || number(o, "version") != ec.SERIALIZED_FONT_INFO_VERSION do continue // cannot use older version
		info := ec.Font_Info {
			bare = {
				pixel_ratio             = number(o, "pixelRatio"),
				font_family             = text(o, "fontFamily"),
				font_weight             = text(o, "fontWeight"),
				font_size               = number(o, "fontSize"),
				font_feature_settings   = text(o, "fontFeatureSettings"),
				font_variation_settings = text(o, "fontVariationSettings"),
				line_height             = int(number(o, "lineHeight")),
				letter_spacing          = number(o, "letterSpacing"),
			},
			version                            = ec.SERIALIZED_FONT_INFO_VERSION,
			is_monospace                       = flag(o, "isMonospace"),
			typical_halfwidth_character_width  = number(o, "typicalHalfwidthCharacterWidth"),
			typical_fullwidth_character_width  = number(o, "typicalFullwidthCharacterWidth"),
			can_use_halfwidth_rightwards_arrow = flag(o, "canUseHalfwidthRightwardsArrow"),
			space_width                        = number(o, "spaceWidth"),
			middot_width                       = number(o, "middotWidth"),
			wsmiddot_width                     = number(o, "wsmiddotWidth"),
			max_digit_width                    = number(o, "maxDigitWidth"),
		}
		write_to_cache(doc, info.bare, info, true)
	}
}

font_measurements_read_font_info :: proc(doc: ^dom.Document, bare_font_info: ec.Bare_Font_Info) -> ec.Font_Info {
	item := bare_font_info
	cache := ensure_cache(doc)
	if info, ok := base.js_map_get(&cache.values, ec.bare_font_info_get_id(&item, context.temp_allocator)); ok do return info
	info := actual_read_font_info(doc, bare_font_info)
	if info.typical_halfwidth_character_width <= 2 || info.typical_fullwidth_character_width <= 2 || info.space_width <= 2 || info.max_digit_width <= 2 {
		// Hey, it's Bug 14341 ... we couldn't read
		info.pixel_ratio = ui.pixel_ratio_get_instance(doc).value
		info.typical_halfwidth_character_width = max(info.typical_halfwidth_character_width, 5)
		info.typical_fullwidth_character_width = max(info.typical_fullwidth_character_width, 5)
		info.space_width = max(info.space_width, 5)
		info.middot_width = max(info.middot_width, 5)
		info.wsmiddot_width = max(info.wsmiddot_width, 5)
		info.max_digit_width = max(info.max_digit_width, 5)
		info.is_trusted = false
	}
	return write_to_cache(doc, bare_font_info, info, false)
}

@(private = "file")
actual_read_font_info :: proc(doc: ^dom.Document, bare_font_info: ec.Bare_Font_Info) -> ec.Font_Info {
	all := make([dynamic]Char_Width_Request, 0, 64, context.temp_allocator)
	monospace := make([dynamic]int, 0, 64, context.temp_allocator) // indices into `all`; the first one is the reference
	add :: proc(chr: string16, type: Char_Width_Request_Type, all: ^[dynamic]Char_Width_Request, monospace: ^[dynamic]int) -> int {
		append(all, Char_Width_Request{chr = chr, type = type})
		index := len(all) - 1
		if monospace != nil do append(monospace, index)
		return index
	}

	typical_halfwidth := add("n", .Regular, &all, &monospace)
	typical_fullwidth := add("\uff4d", .Regular, &all, nil)
	space := add(" ", .Regular, &all, &monospace)
	digits: [10]int
	@(static, rodata) digit_texts := [10]string16{"0", "1", "2", "3", "4", "5", "6", "7", "8", "9"}
	for &digit, i in digits do digit = add(digit_texts[i], .Regular, &all, &monospace)

	// monospace test: used for whitespace rendering
	rightwards_arrow := add("→", .Regular, &all, &monospace)
	halfwidth_rightwards_arrow := add("￫", .Regular, &all, nil)
	middot := add("\u00b7", .Regular, &all, &monospace) // MIDDLE DOT
	wsmiddot := add("\u2e31", .Regular, &all, nil) // WORD SEPARATOR MIDDLE DOT

	// monospace test: some characters
	for chr in ([?]string16{"|", "/", "-", "_", "i", "l", "m", "%"}) {
		add(chr, .Regular, &all, &monospace)
		add(chr, .Italic, &all, &monospace)
		add(chr, .Bold, &all, &monospace)
	}
	if bare_font_info.font_feature_settings != ec.FONT_LIGATURES_OFF {
		for text in ([?]string16{"fi", "<=", "=>", "==="}) do add(text, .Regular, &all, &monospace)
	}

	read_char_widths(doc, bare_font_info, all[:])

	max_digit_width: f64
	for digit in digits do max_digit_width = max(max_digit_width, all[digit].width)

	is_monospace := true
	reference_width := all[monospace[0]].width
	for index in monospace[1:] {
		diff := reference_width * f64(len(all[index].chr)) - all[index].width
		if diff < -0.005 || diff > 0.005 {
			is_monospace = false
			break
		}
	}

	can_use_halfwidth_rightwards_arrow := true
	// using a halfwidth rightwards arrow would break monospace...
	if is_monospace && all[halfwidth_rightwards_arrow].width != reference_width do can_use_halfwidth_rightwards_arrow = false
	// using a halfwidth rightwards arrow would paint a larger arrow than a regular rightwards arrow
	if all[halfwidth_rightwards_arrow].width > all[rightwards_arrow].width do can_use_halfwidth_rightwards_arrow = false

	info := ec.Font_Info {
		bare                               = bare_font_info,
		version                            = ec.SERIALIZED_FONT_INFO_VERSION,
		is_trusted                         = true,
		is_monospace                       = is_monospace,
		typical_halfwidth_character_width  = all[typical_halfwidth].width,
		typical_fullwidth_character_width  = all[typical_fullwidth].width,
		can_use_halfwidth_rightwards_arrow = can_use_halfwidth_rightwards_arrow,
		space_width                        = all[space].width,
		middot_width                       = all[middot].width,
		wsmiddot_width                     = all[wsmiddot].width,
		max_digit_width                    = max_digit_width,
	}
	info.pixel_ratio = ui.pixel_ratio_get_instance(doc).value
	return info
}

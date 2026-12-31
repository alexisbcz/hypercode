// Ported from vscode/src/vs/editor/common/services/languageFeatureDebounce.ts (MIT)
package editor_common

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:log"
import "core:strings"

import "hc:base"

// How long to wait before a feature asks its providers again, from the time that they needed before. In milliseconds.
Feature_Debounce_Information :: struct {
	name:           string, // owned
	registry:       rawptr,
	providers_hash: proc(registry: rawptr, model: ^Text_Model) -> u64,
	cache:          base.Lru_Cache(u64, ^base.Sliding_Window_Average), // by model and its providers
	default:        int,
	min:            int,
	max:            int,
	fixed:          bool, // always `default`
	allocator:      runtime.Allocator,
}

Language_Feature_Debounce_Service :: struct {
	data:      base.Js_Map(string, ^Feature_Debounce_Information), // owns the keys
	is_dev:    bool,
	allocator: runtime.Allocator,
}

// With `is_dev` the times do not adapt.
language_feature_debounce_service_init :: proc(s: ^Language_Feature_Debounce_Service, is_dev := false, allocator := context.allocator) {
	s^ = {is_dev = is_dev, allocator = allocator}
	base.js_map_init(&s.data, allocator)
}

language_feature_debounce_service_destroy :: proc(s: ^Language_Feature_Debounce_Service) {
	cursor: base.Js_Map_Cursor
	for key, info in base.js_map_next(&s.data, &cursor) {
		delete(key, s.allocator)
		delete(info.name, s.allocator)
		if !info.fixed do base.lru_cache_destroy(&info.cache)
		free(info, s.allocator)
	}
	base.js_map_destroy(&s.data)
	s^ = {}
}

// The information for a feature. The same one for the same registry, `min` and `key`. `max` 0 is min². The registry must outlive
// the service, which owns the result.
language_feature_debounce_service_for :: proc(
	s: ^Language_Feature_Debounce_Service,
	registry: ^Language_Feature_Registry($T),
	name: string,
	min := 50,
	max := 0,
	key := "",
) -> ^Feature_Debounce_Information {
	return debounce_information_for(s, registry, proc(registry: rawptr, model: ^Text_Model) -> u64 {
		providers := language_feature_registry_all(cast(^Language_Feature_Registry(T))registry, model, context.temp_allocator)
		return hash.fnv64a((cast([^]byte)raw_data(providers))[:len(providers) * size_of(rawptr)])
	}, name, min, max if max != 0 else min * min, key)
}

@(private)
debounce_information_for :: proc(
	s: ^Language_Feature_Debounce_Service,
	registry: rawptr,
	providers_hash: proc(registry: rawptr, model: ^Text_Model) -> u64,
	name: string,
	min, max: int,
	key: string,
) -> ^Feature_Debounce_Information {
	text: [64]u8
	full_key := strings.concatenate({fmt.bprintf(text[:], "%p,%d,", registry, min), key}, context.temp_allocator)
	if info, ok := base.js_map_get(&s.data, full_key); ok do return info

	info := new(Feature_Debounce_Information, s.allocator)
	info^ = {
		name           = strings.clone(name, s.allocator),
		registry       = registry,
		providers_hash = providers_hash,
		default        = min * 3 / 2,
		min            = min,
		max            = max,
		fixed          = s.is_dev,
		allocator      = s.allocator,
	}
	if s.is_dev {
		log.debugf("[DEBOUNCE: %s] is disabled in developed mode", name)
	} else {
		// default is overall default or derived from min-value
		if average := overall_average(s); average != 0 do info.default = average
		base.lru_cache_init(&info.cache, 50, 0.7, s.allocator)
		info.cache.data = info
		info.cache.on_drop = proc(data: rawptr, _: u64, average: ^base.Sliding_Window_Average) {
			info := cast(^Feature_Debounce_Information)data
			base.sliding_window_average_destroy(average, info.allocator)
			free(average, info.allocator)
		}
	}
	base.js_map_set(&s.data, strings.clone(full_key, s.allocator), info)
	return info
}

// Average of all language features. Not a great value but an approximation
@(private = "file")
overall_average :: proc(s: ^Language_Feature_Debounce_Service) -> int {
	result: base.Moving_Average
	cursor: base.Js_Map_Cursor
	for _, info in base.js_map_next(&s.data, &cursor) do base.moving_average_update(&result, f64(feature_debounce_information_default(info)))
	return int(result.value)
}

@(private = "file")
key_of :: proc(info: ^Feature_Debounce_Information, model: ^Text_Model) -> u64 {
	return hash.fnv64a(transmute([]byte)model.id, info.providers_hash(info.registry, model))
}

feature_debounce_information_get :: proc(info: ^Feature_Debounce_Information, model: ^Text_Model) -> int {
	if info.fixed do return info.default
	average := base.lru_cache_get(&info.cache, key_of(info, model)) or_else nil
	if average == nil do return feature_debounce_information_default(info)
	return int(clamp(average.value, f64(info.min), f64(info.max)))
}

// Adds a measured time and returns the new delay.
feature_debounce_information_update :: proc(info: ^Feature_Debounce_Information, model: ^Text_Model, value: f64) -> int {
	if info.fixed do return info.default
	key := key_of(info, model)
	average := base.lru_cache_get(&info.cache, key) or_else nil
	if average == nil {
		average = new(base.Sliding_Window_Average, info.allocator)
		base.sliding_window_average_init(average, 6, info.allocator)
		base.lru_cache_set(&info.cache, key, average)
	}
	return int(clamp(base.sliding_window_average_update(average, value), f64(info.min), f64(info.max)))
}

feature_debounce_information_default :: proc(info: ^Feature_Debounce_Information) -> int {
	if info.fixed do return info.default
	result: base.Moving_Average
	cursor: base.Js_Map_Cursor
	for _, average in base.lru_cache_next(&info.cache, &cursor) do base.moving_average_update(&result, average.value)
	value := int(result.value)
	return clamp(value if value != 0 else info.default, info.min, info.max)
}

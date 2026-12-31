// Ported from vscode/src/vs/editor/common/languages/languageConfigurationRegistry.ts (MIT)
package editor_common

import "base:runtime"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

import "hc:base"
import "hc:platform"
import "hc:regex"

// What comment commands insert. "" = not configured.
Comments_Configuration :: struct {
	line_comment_token:        string16,
	line_comment_no_indent:    bool,
	block_comment_start_token: string16,
	block_comment_end_token:   string16,
}

// language_id "" means all languages.
Language_Configuration_Service_Change_Event :: struct {
	language_id: string,
}

language_configuration_service_change_event_affects :: proc(e: Language_Configuration_Service_Change_Event, language_id: string) -> bool {
	return e.language_id == "" || e.language_id == language_id
}

// ---- service

Language_Configuration_Service :: struct {
	registry:              Language_Configuration_Registry,
	configuration_service: ^platform.Configuration_Service,
	language_service:      ^Language_Service,
	on_did_change:         base.Emitter(Language_Configuration_Service_Change_Event),
	configurations:        map[string]^Resolved_Language_Configuration, // the current ones; the keys belong to the values
	retired:               [dynamic]^Resolved_Language_Configuration,
	loaded:                map[string]bool, // languages whose built-in configuration is registered
	subscriptions:         [2]base.Disposable,
	allocator:             runtime.Allocator,
}

@(private = "file")
BRACKETS_KEY :: "editor.language.brackets"
@(private = "file")
COLORIZED_BRACKET_PAIRS_KEY :: "editor.language.colorizedBracketPairs"

// The priority of configurations from the language data; `register` uses 0.
@(private = "file")
BUILT_IN_PRIORITY :: 50

// Both services are borrowed and must live longer. Free with language_configuration_service_destroy.
language_configuration_service_create :: proc(
	configuration_service: ^platform.Configuration_Service,
	language_service: ^Language_Service,
	allocator := context.allocator,
) -> ^Language_Configuration_Service {
	s := new(Language_Configuration_Service, allocator)
	s.allocator = allocator
	s.configuration_service = configuration_service
	s.language_service = language_service
	s.configurations.allocator = allocator
	s.retired.allocator = allocator
	s.loaded.allocator = allocator
	language_configuration_registry_init(&s.registry, allocator)
	s.subscriptions[0] = base.subscribe(&configuration_service.on_did_change_configuration, s, on_configuration_change)
	s.subscriptions[1] = base.subscribe(&s.registry.on_did_change, s, proc(data: rawptr, language_id: string) {
		s := cast(^Language_Configuration_Service)data
		retire(s, language_id)
		base.fire(&s.on_did_change, Language_Configuration_Service_Change_Event{language_id})
	})
	return s
}

language_configuration_service_destroy :: proc(s: ^Language_Configuration_Service) {
	if s == nil do return
	for &d in s.subscriptions do base.dispose(&d)
	for _, config in s.configurations do resolved_language_configuration_destroy(config)
	for config in s.retired do resolved_language_configuration_destroy(config)
	delete(s.configurations)
	delete(s.retired)
	for id in s.loaded do delete(id, s.allocator)
	delete(s.loaded)
	language_configuration_registry_destroy(&s.registry)
	base.emitter_destroy(&s.on_did_change)
	free(s, s.allocator)
}

// A configuration with a higher priority wins, field by field; at equal priority the later one does. `configuration` is
// borrowed until the result is disposed.
language_configuration_service_register :: proc(
	s: ^Language_Configuration_Service,
	language_id: string,
	configuration: ^Language_Configuration,
	priority := 0,
) -> base.Disposable {
	return language_configuration_registry_register(&s.registry, language_id, configuration, priority)
}

// Never nil: an unknown language has an empty configuration. The result is immutable. It stays valid until the service is
// destroyed, also after the configuration has changed, because bracket trees keep pointers into it.
language_configuration_service_get_language_configuration :: proc(s: ^Language_Configuration_Service, language_id: string) -> ^Resolved_Language_Configuration {
	if config, ok := s.configurations[language_id]; ok do return config
	// Tokens of embedded languages carry the names of `highlights`.
	id := language_id
	if !language_service_is_registered_language_id(s.language_service, id) {
		if mapped, ok := language_service_get_language_id_by_highlights_name(s.language_service, id); ok do id = mapped
		if config, ok := s.configurations[id]; ok do return config
	}
	if id not_in s.loaded {
		s.loaded[strings.clone(id, s.allocator)] = true
		if built_in := language_data_get_configuration(id); built_in != nil {
			// Lives as long as the process, so it is never unregistered. No event: nobody has seen the language without it.
			add_contribution(&s.registry, id, built_in, BUILT_IN_PRIORITY)
		}
	}
	config := resolved_language_configuration_create(id, compute_config(s, id), s.allocator)
	s.configurations[config.language_id] = config
	return config
}

@(private = "file")
retire :: proc(s: ^Language_Configuration_Service, language_id: string) {
	if config, ok := s.configurations[language_id]; ok {
		delete_key(&s.configurations, language_id)
		append(&s.retired, config)
	}
}

@(private = "file")
on_configuration_change :: proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
	s := cast(^Language_Configuration_Service)data
	is_ours :: proc(keys: []string) -> bool {
		return slice.contains(keys, BRACKETS_KEY) || slice.contains(keys, COLORIZED_BRACKET_PAIRS_KEY)
	}
	if is_ours(e.change.keys) {
		for _, config in s.configurations do append(&s.retired, config)
		clear(&s.configurations)
		base.fire(&s.on_did_change, Language_Configuration_Service_Change_Event{})
		return
	}
	for override in e.change.overrides {
		if !is_ours(override.keys) || !language_service_is_registered_language_id(s.language_service, override.identifier) do continue
		retire(s, override.identifier)
		base.fire(&s.on_did_change, Language_Configuration_Service_Change_Event{override.identifier})
	}
}

// Combines the registered configurations with the settings of the user. The bracket texts from settings are in the temporary
// allocator; resolved_language_configuration_create copies them.
@(private = "file")
compute_config :: proc(s: ^Language_Configuration_Service, language_id: string) -> Language_Configuration {
	config := combine_contributions(&s.registry, language_id)
	if !language_service_is_registered_language_id(s.language_service, language_id) do return config
	if pairs, ok := custom_bracket_pairs(s, BRACKETS_KEY, language_id).?; ok do config.brackets = pairs
	if pairs, ok := custom_bracket_pairs(s, COLORIZED_BRACKET_PAIRS_KEY, language_id).?; ok do config.colorized_bracket_pairs = pairs
	return config
}

@(private = "file")
custom_bracket_pairs :: proc(s: ^Language_Configuration_Service, key, language_id: string) -> Maybe([]Character_Pair) {
	value := platform.configuration_service_get_value(s.configuration_service, key, {override_identifier = language_id})
	list, is_list := value.(^base.Js_Array)
	if !is_list do return nil
	pairs := make([dynamic]Character_Pair, context.temp_allocator)
	for item in list.items {
		pair, is_pair := item.(^base.Js_Array)
		if !is_pair || len(pair.items) != 2 do continue
		open, open_ok := pair.items[0].(string)
		close, close_ok := pair.items[1].(string)
		if !open_ok || !close_ok do continue // upstream would fail later
		append(&pairs, Character_Pair{base.string_to_utf16(open, context.temp_allocator), base.string_to_utf16(close, context.temp_allocator)})
	}
	return pairs[:]
}

// The whitespace at the start of the line, up to `column`. Borrowed until the next edit.
get_indentation_at_position :: proc(model: ^Text_Model, line_number, column: int) -> string16 {
	indentation := base.get_leading_whitespace(text_model_get_line_content(model, line_number))
	return indentation[:min(len(indentation), column - 1)]
}

// ---- registry

@(private = "file")
Contribution :: struct {
	id:            u64, // also the order
	configuration: ^Language_Configuration,
	priority:      int,
}

Language_Configuration_Registry :: struct {
	entries:       map[string][dynamic]Contribution, // sorted by priority, then order; the keys are owned
	last_id:       u64,
	on_did_change: base.Emitter(string), // the language id
	allocator:     runtime.Allocator,
}

@(private = "file")
plaintext_pairs := [?]Character_Pair{{"(", ")"}, {"[", "]"}, {"{", "}"}}
@(private = "file")
plaintext_surrounding_pairs := [?]Auto_Closing_Pair{{"{", "}"}, {"[", "]"}, {"(", ")"}, {"<", ">"}, {"\"", "\""}, {"'", "'"}, {"`", "`"}}
@(private = "file")
plaintext_configuration: Language_Configuration

language_configuration_registry_init :: proc(r: ^Language_Configuration_Registry, allocator := context.allocator) {
	r^ = {allocator = allocator}
	r.entries.allocator = allocator
	plaintext_configuration = {
		brackets                = plaintext_pairs[:],
		surrounding_pairs       = plaintext_surrounding_pairs[:],
		colorized_bracket_pairs = []Character_Pair{},
		folding                 = Folding_Rules{off_side = true},
	}
	add_contribution(r, PLAINTEXT_LANGUAGE_ID, &plaintext_configuration, 0)
}

language_configuration_registry_destroy :: proc(r: ^Language_Configuration_Registry) {
	for key, list in r.entries {
		delete(list)
		delete(key, r.allocator)
	}
	delete(r.entries)
	base.emitter_destroy(&r.on_did_change)
}

language_configuration_registry_register :: proc(
	r: ^Language_Configuration_Registry,
	language_id: string,
	configuration: ^Language_Configuration,
	priority := 0,
) -> base.Disposable {
	id := add_contribution(r, language_id, configuration, priority)
	base.fire(&r.on_did_change, language_id)
	return {data = r, id = id, dispose = proc(data: rawptr, id: u64) {
		r := cast(^Language_Configuration_Registry)data
		for key, &list in r.entries do for c, i in list do if c.id == id {
			ordered_remove(&list, i)
			base.fire(&r.on_did_change, key)
			return
		}
	}}
}

@(private = "file")
add_contribution :: proc(r: ^Language_Configuration_Registry, language_id: string, configuration: ^Language_Configuration, priority: int) -> u64 {
	if language_id not_in r.entries do r.entries[strings.clone(language_id, r.allocator)] = make([dynamic]Contribution, r.allocator)
	list := &r.entries[language_id]
	r.last_id += 1
	at := len(list)
	for at > 0 && list[at - 1].priority > priority do at -= 1
	inject_at(list, at, Contribution{r.last_id, configuration, priority})
	return r.last_id
}

// Empty if nothing is registered. The parts are borrowed from the registered configurations.
@(private = "file")
combine_contributions :: proc(r: ^Language_Configuration_Registry, language_id: string) -> (result: Language_Configuration) {
	list, ok := r.entries[language_id]
	if !ok do return
	for c in list {
		entry := c.configuration
		if entry.comments != nil do result.comments = entry.comments
		if entry.brackets != nil do result.brackets = entry.brackets
		if entry.word_pattern != nil do result.word_pattern = entry.word_pattern
		if entry.indentation_rules != nil do result.indentation_rules = entry.indentation_rules
		if entry.on_enter_rules != nil do result.on_enter_rules = entry.on_enter_rules
		if entry.auto_closing_pairs != nil do result.auto_closing_pairs = entry.auto_closing_pairs
		if entry.surrounding_pairs != nil do result.surrounding_pairs = entry.surrounding_pairs
		if entry.colorized_bracket_pairs != nil do result.colorized_bracket_pairs = entry.colorized_bracket_pairs
		if entry.auto_close_before != "" do result.auto_close_before = entry.auto_close_before
		if entry.folding != nil do result.folding = entry.folding
		if entry.electric_character_doc_comment != nil do result.electric_character_doc_comment = entry.electric_character_doc_comment
	}
	return
}

// ---- resolved configuration

// Immutable, except for parts that are created when first used (main thread).
Resolved_Language_Configuration :: struct {
	language_id:               string,
	underlying_config:         Language_Configuration,
	comments:                  Maybe(Comments_Configuration),
	character_pair:            Character_Pair_Support,
	indent_rules_support:      ^Indent_Rules_Support, // nil without indentation rules
	indentation_rules:         ^Indentation_Rule, // may be nil
	folding_rules:             Folding_Rules,
	brackets_new:              ^Language_Brackets_Configuration, // for the bracket pair tree
	on_enter_support:          Maybe(On_Enter_Support),
	rich_edit_brackets:        ^Rich_Edit_Brackets, // see resolved_language_configuration_get_brackets
	auto_closing_pairs:        ^Auto_Closing_Pairs, // see resolved_language_configuration_get_auto_closing_pairs
	arena:                     virtual.Arena, // everything above
	allocator:                 runtime.Allocator,
}

// Copies the id and the brackets; the rest of `config` is borrowed. Free with resolved_language_configuration_destroy.
resolved_language_configuration_create :: proc(
	language_id: string,
	config: Language_Configuration,
	allocator := context.allocator,
) -> ^Resolved_Language_Configuration {
	r := new(Resolved_Language_Configuration, allocator)
	r.allocator = allocator
	arena := virtual.arena_allocator(&r.arena)
	r.language_id = strings.clone(language_id, arena)
	r.underlying_config = config
	r.underlying_config.brackets = clone_pairs(config.brackets, arena)
	r.underlying_config.colorized_bracket_pairs = clone_pairs(config.colorized_bracket_pairs, arena)
	c := &r.underlying_config
	if c.brackets != nil || c.indentation_rules != nil || c.on_enter_rules != nil {
		r.on_enter_support = on_enter_support_create(c.brackets, c.on_enter_rules.? or_else nil, arena)
	}
	if rule, ok := c.comments.?; ok {
		comments := Comments_Configuration {
			line_comment_token     = rule.line_comment,
			line_comment_no_indent = rule.line_comment_no_indent,
		}
		if block, has_block := rule.block_comment.?; has_block {
			comments.block_comment_start_token = block[0]
			comments.block_comment_end_token = block[1]
		}
		r.comments = comments
	}
	r.character_pair = character_pair_support_create(c, arena)
	if c.indentation_rules != nil {
		r.indentation_rules = c.indentation_rules
		r.indent_rules_support = new(Indent_Rules_Support, arena)
		r.indent_rules_support.indentation_rules = c.indentation_rules
	}
	r.folding_rules = c.folding.? or_else {}
	r.brackets_new = language_brackets_configuration_create(r.language_id, c, arena)
	return r
}

resolved_language_configuration_destroy :: proc(r: ^Resolved_Language_Configuration) {
	if r == nil do return
	virtual.arena_destroy(&r.arena)
	free(r, r.allocator)
}

@(private = "file")
clone_pairs :: proc(pairs: Maybe([]Character_Pair), allocator := context.allocator) -> Maybe([]Character_Pair) {
	list, ok := pairs.?
	if !ok do return nil
	out := make([]Character_Pair, len(list), allocator)
	for p, i in list do out[i] = {base.text_clone(p[0], allocator), base.text_clone(p[1], allocator)}
	return out
}

// Never nil.
resolved_language_configuration_get_word_definition :: proc(r: ^Resolved_Language_Configuration) -> ^regex.Regex {
	pattern := r.underlying_config.word_pattern
	return ensure_valid_word_definition(lazy_reg_exp_regex(pattern) if pattern != nil else nil)
}

// nil if the language has no brackets.
resolved_language_configuration_get_brackets :: proc(r: ^Resolved_Language_Configuration) -> ^Rich_Edit_Brackets {
	if r.rich_edit_brackets == nil {
		if pairs, ok := r.underlying_config.brackets.?; ok {
			r.rich_edit_brackets = rich_edit_brackets_create(r.language_id, pairs, virtual.arena_allocator(&r.arena))
		}
	}
	return r.rich_edit_brackets
}

// `electricCharacter.getElectricCharacters()`. The caller frees the slice only.
resolved_language_configuration_get_electric_characters :: proc(r: ^Resolved_Language_Configuration, allocator := context.allocator) -> []string16 {
	return bracket_electric_character_support_get_electric_characters(resolved_language_configuration_get_brackets(r), allocator)
}

// `electricCharacter.onElectricCharacter()`.
resolved_language_configuration_on_electric_character :: proc(
	r: ^Resolved_Language_Configuration,
	character: string16,
	tokens: Scoped_Line_Tokens,
	column: int,
) -> (
	Electric_Action,
	bool,
) {
	return bracket_electric_character_support_on_electric_character(resolved_language_configuration_get_brackets(r), character, tokens, column)
}

resolved_language_configuration_on_enter :: proc(
	r: ^Resolved_Language_Configuration,
	auto_indent: Editor_Auto_Indent_Strategy,
	previous_line_text, before_enter_text, after_enter_text: string16,
) -> (
	Enter_Action,
	bool,
) {
	support, ok := &r.on_enter_support.?
	if !ok do return {}, false
	return on_enter_support_on_enter(support, auto_indent, previous_line_text, before_enter_text, after_enter_text)
}

// Shared and immutable; lives as long as the configuration.
resolved_language_configuration_get_auto_closing_pairs :: proc(r: ^Resolved_Language_Configuration) -> ^Auto_Closing_Pairs {
	if r.auto_closing_pairs == nil {
		r.auto_closing_pairs = auto_closing_pairs_create(r.character_pair.auto_closing_pairs, virtual.arena_allocator(&r.arena))
	}
	return r.auto_closing_pairs
}

resolved_language_configuration_get_auto_close_before_set :: proc(r: ^Resolved_Language_Configuration, for_quotes: bool) -> string16 {
	return character_pair_support_get_auto_close_before_set(&r.character_pair, for_quotes)
}

resolved_language_configuration_get_surrounding_pairs :: proc(r: ^Resolved_Language_Configuration) -> []Auto_Closing_Pair {
	return r.character_pair.surrounding_pairs
}

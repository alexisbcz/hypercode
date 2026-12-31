// Ported from vscode/src/vs/workbench/contrib/codeEditor/common/languageConfigurationExtensionPoint.ts (MIT)
//
// The languages that upstream gets from the `contributes.languages` of the built-in extensions. The assets are made by
// scripts/gen/language_configs.py, which describes their format. Main thread only. Everything returned lives as long as the
// process.
package editor_common

import "base:runtime"
import "core:mem/virtual"
import "core:strings"

import "hc:base"
import "hc:regex"

@(private = "file")
LANGUAGES := #load("../../assets/languages/languages.json", string)

@(private = "file")
CONFIGURATIONS := #load("../../assets/languages/configurations.jsonl", string)

@(private = "file")
Data :: struct {
	arena:          virtual.Arena,
	languages:      []Language_Extension_Point,
	numbers:        map[string]int, // language id -> line in CONFIGURATIONS
	lines:          []string,
	configurations: []^Language_Configuration, // nil: not parsed yet
}

@(private = "file")
data: ^Data

// Several entries may describe the same language.
language_data_get_languages :: proc() -> []Language_Extension_Point {
	return load().languages
}

// nil if there is none.
language_data_get_configuration :: proc(language_id: string) -> ^Language_Configuration {
	d := load()
	number, ok := d.numbers[language_id]
	if !ok do return nil
	if d.configurations[number] == nil {
		root := base.json_parse_utf8(d.lines[number], nil, allocator = context.temp_allocator)
		d.configurations[number] = to_configuration(root.(^base.Js_Object), virtual.arena_allocator(&d.arena))
	}
	return d.configurations[number]
}

@(private = "file")
load :: proc() -> ^Data {
	if data != nil do return data
	data = new(Data, runtime.heap_allocator())
	arena := virtual.arena_allocator(&data.arena)

	data.lines = strings.split_lines(strings.trim_right(CONFIGURATIONS, "\n"), arena)
	data.configurations = make([]^Language_Configuration, len(data.lines), arena)
	data.numbers = make(map[string]int, arena)

	root := base.json_parse_utf8(LANGUAGES, nil, allocator = arena)
	items := root.(^base.Js_Array).items[:]
	data.languages = make([]Language_Extension_Point, len(items), arena)
	for item, i in items {
		o := item.(^base.Js_Object)
		language := &data.languages[i]
		language^ = {
			id                = base.js_object_get(o, "id").(string),
			extensions        = strings_of(o, "ext", arena),
			filenames         = strings_of(o, "files", arena),
			filename_patterns = strings_of(o, "patterns", arena),
			first_line        = base.js_object_get(o, "first").(string) or_else "",
			mimetypes         = strings_of(o, "mime", arena),
			is_primary        = base.js_object_get(o, "primary").(bool) or_else false,
			highlights_name   = base.js_object_get(o, "hl").(string) or_else "",
		}
		if base.js_object_has(o, "names") do language.aliases = strings_of(o, "names", arena)
		if number, ok := base.js_object_get(o, "conf").(f64); ok do data.numbers[language.id] = int(number)
	}
	return data
}

// Borrows the strings.
@(private = "file")
strings_of :: proc(o: ^base.Js_Object, key: string, allocator: runtime.Allocator) -> []string {
	list, ok := base.js_object_get(o, key).(^base.Js_Array)
	if !ok do return nil
	out := make([]string, len(list.items), allocator)
	for item, i in list.items do out[i] = item.(string)
	return out
}

@(private = "file")
to_configuration :: proc(o: ^base.Js_Object, arena: runtime.Allocator) -> ^Language_Configuration {
	c := new(Language_Configuration, arena)
	line, block := text_of(o, "line", arena), pair_of(base.js_object_get(o, "block"), arena)
	if len(line) > 0 || block != nil {
		c.comments = Comment_Rule {
			line_comment           = line,
			line_comment_no_indent = base.js_object_get(o, "noIndent").(bool) or_else false,
			block_comment          = block,
		}
	}
	c.brackets = pairs_of(o, "brackets", arena)
	c.colorized_bracket_pairs = pairs_of(o, "colorized", arena)
	c.word_pattern = pattern_of(o, "word", arena)
	c.auto_close_before = text_of(o, "closeBefore", arena)

	increase, decrease := pattern_of(o, "inc", arena), pattern_of(o, "dec", arena)
	if increase != nil && decrease != nil {
		c.indentation_rules = new(Indentation_Rule, arena)
		c.indentation_rules^ = {
			decrease_indent_pattern  = decrease,
			increase_indent_pattern  = increase,
			indent_next_line_pattern = pattern_of(o, "next", arena),
			un_indented_line_pattern = pattern_of(o, "unindented", arena),
		}
	}

	if list, ok := base.js_object_get(o, "enter").(^base.Js_Array); ok {
		rules := make([]On_Enter_Rule, len(list.items), arena)
		for item, i in list.items {
			rule := item.(^base.Js_Object)
			rules[i] = {
				before_text        = pattern_of(rule, "before", arena),
				after_text         = pattern_of(rule, "after", arena),
				previous_line_text = pattern_of(rule, "prev", arena),
				action             = {
					indent_action = Indent_Action(int(base.js_object_get(rule, "indent").(f64) or_else 0)),
					append_text   = text_of(rule, "append", arena),
					remove_text   = int(base.js_object_get(rule, "remove").(f64) or_else 0),
				},
			}
		}
		c.on_enter_rules = rules
	}

	if list, ok := base.js_object_get(o, "close").(^base.Js_Array); ok {
		pairs := make([]Auto_Closing_Pair_Conditional, len(list.items), arena)
		for item, i in list.items {
			fields := item.(^base.Js_Array).items[:]
			pairs[i] = {
				pair          = {to_text(fields[0], arena), to_text(fields[1], arena)},
				not_in_tokens = transmute(bit_set[Auto_Closing_Pair_Not_In;u8])u8(fields[2].(f64)),
				before_text   = to_pattern(fields[3], arena) if len(fields) > 3 else nil,
			}
		}
		c.auto_closing_pairs = pairs
	}

	if list, ok := base.js_object_get(o, "surround").(^base.Js_Array); ok {
		pairs := make([]Auto_Closing_Pair, len(list.items), arena)
		for item, i in list.items {
			fields := item.(^base.Js_Array).items[:]
			pairs[i] = {to_text(fields[0], arena), to_text(fields[1], arena)}
		}
		c.surrounding_pairs = pairs
	}

	off_side := base.js_object_get(o, "offSide").(bool) or_else false
	start, end := pattern_of(o, "start", arena), pattern_of(o, "end", arena)
	if off_side || (start != nil && end != nil) {
		folding := Folding_Rules{off_side = off_side}
		if start != nil && end != nil do folding.markers = Folding_Markers{start, end}
		c.folding = folding
	}
	if doc, ok := pair_of(base.js_object_get(o, "doc"), arena).?; ok do c.electric_character_doc_comment = Doc_Comment{doc[0], doc[1]}
	return c
}

@(private = "file")
to_text :: proc(v: base.Js_Value, arena: runtime.Allocator) -> string16 {
	return base.string_to_utf16(v.(string) or_else "", arena)
}

@(private = "file")
text_of :: proc(o: ^base.Js_Object, key: string, arena: runtime.Allocator) -> string16 {
	return to_text(base.js_object_get(o, key), arena)
}

@(private = "file")
pair_of :: proc(v: base.Js_Value, arena: runtime.Allocator) -> Maybe(Character_Pair) {
	list, ok := v.(^base.Js_Array)
	if !ok do return nil
	return Character_Pair{to_text(list.items[0], arena), to_text(list.items[1], arena)}
}

@(private = "file")
pairs_of :: proc(o: ^base.Js_Object, key: string, arena: runtime.Allocator) -> Maybe([]Character_Pair) {
	list, ok := base.js_object_get(o, key).(^base.Js_Array)
	if !ok do return nil
	out := make([]Character_Pair, len(list.items), arena)
	for item, i in list.items do out[i] = pair_of(item, arena).?
	return out
}

// "pattern" or ["pattern", "flags"]
@(private = "file")
to_pattern :: proc(v: base.Js_Value, arena: runtime.Allocator) -> ^Lazy_Reg_Exp {
	#partial switch value in v {
	case string:
		return lazy_reg_exp_create(base.string_to_utf16(value, context.temp_allocator), {}, arena)
	case ^base.Js_Array:
		flags, _ := regex.parse_flags(value.items[1].(string))
		return lazy_reg_exp_create(base.string_to_utf16(value.items[0].(string), context.temp_allocator), flags, arena)
	}
	return nil
}

@(private = "file")
pattern_of :: proc(o: ^base.Js_Object, key: string, arena: runtime.Allocator) -> ^Lazy_Reg_Exp {
	return to_pattern(base.js_object_get(o, key), arena)
}

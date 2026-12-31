// Ported from vscode/src/vs/editor/browser/config/migrateOptions.ts (MIT)
package editor_browser

import "base:runtime"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"

// Old options become new ones, in an object of settings (without "editor.") or in the raw options of an editor. Raw options only
// have names that still exist, so migrate a settings object before editor_options_from_object.
@(private = "file")
Target :: struct {
	object:    ^base.Js_Object, // or
	options:   ^ec.Editor_Options,
	allocator: runtime.Allocator, // owns the values
}

@(private = "file")
Migration :: struct {
	key:     string,
	migrate: proc(value: base.Js_Value, t: ^Target),
	simple:  []Simple, // instead of `migrate`: values and what replaces them
}

@(private = "file")
Simple :: struct {
	old, new_: base.Js_Value,
}

// Compatibility with old options. The values belong to `allocator`.
migrate_options :: proc(options: ^ec.Editor_Options, allocator := context.allocator) {
	apply_all(&Target{options = options, allocator = allocator})
}

// The same for the settings below "editor". The object and its values belong to `allocator`.
migrate_options_object :: proc(object: ^base.Js_Object, allocator := context.allocator) {
	apply_all(&Target{object = object, allocator = allocator})
}

@(private = "file")
apply_all :: proc(t: ^Target) {
	for m in migrations {
		value := read(t, m.key)
		if m.migrate != nil {
			m.migrate(value, t)
			continue
		}
		if value == nil do continue
		for entry in m.simple {
			if type_and_value_equal(value, entry.old) {
				write(t, m.key, entry.new_)
				break
			}
		}
	}
	// Js objects cannot be constants
	enable :: proc(t: ^Target, key: string) {
		value, is_bool := read(t, key).(bool)
		if !is_bool do return
		object := base.js_object_create(context.temp_allocator)
		base.js_object_set(object, "enabled", value)
		write(t, key, object)
	}
	enable(t, "hover")
	enable(t, "parameterHints")
	// This one is about what the object above has
	if enabled, is_bool := read(t, "hover.enabled").(bool); is_bool do write(t, "hover.enabled", enabled ? "on" : "off")
}

@(private = "file")
type_and_value_equal :: proc(a, b: base.Js_Value) -> bool {
	#partial switch x in a {
	case bool:
		y, ok := b.(bool)
		return ok && x == y
	case string:
		y, ok := b.(string)
		return ok && x == y
	}
	return false
}

@(private = "file")
read :: proc(t: ^Target, key: string) -> base.Js_Value {
	first, _, rest := strings.partition(key, ".")
	value: base.Js_Value
	if t.object != nil do value = base.js_object_get(t.object, first)
	else if option, ok := ec.editor_option_from_name(first); ok do value = t.options.values[option]
	for rest != "" {
		object, is_object := value.(^base.Js_Object)
		if !is_object do return nil
		first, _, rest = strings.partition(rest, ".")
		value = base.js_object_get(object, first)
	}
	return value
}

// Copies the value. nil removes the option.
@(private = "file")
write :: proc(t: ^Target, key: string, value: base.Js_Value) {
	set :: proc(object: ^base.Js_Object, key: string, value: base.Js_Value, allocator: runtime.Allocator) {
		if value == nil do base.js_object_delete(object, key)
		else do base.js_object_set(object, key, base.js_value_clone(value, allocator))
	}
	first, _, rest := strings.partition(key, ".")
	object := t.object
	if object == nil {
		option, ok := ec.editor_option_from_name(first)
		if !ok do return
		slot := &t.options.values[option]
		if rest == "" {
			old := slot^
			slot^ = base.js_value_clone(value, t.allocator)
			base.js_value_destroy(old, t.allocator)
			return
		}
		if base.js_value_is_falsy(slot^) {
			base.js_value_destroy(slot^, t.allocator)
			slot^ = base.js_object_create(t.allocator)
		}
		is_object: bool
		if object, is_object = slot.(^base.Js_Object); !is_object do return
		first, _, rest = strings.partition(rest, ".")
	}
	for rest != "" {
		if base.js_value_is_falsy(base.js_object_get(object, first)) do set(object, first, base.js_object_create(context.temp_allocator), t.allocator)
		next, is_object := base.js_object_get(object, first).(^base.Js_Object)
		if !is_object do return
		object = next
		first, _, rest = strings.partition(rest, ".")
	}
	set(object, first, value, t.allocator)
}

// Moves a value to another name, unless that already has one.
@(private = "file")
rename :: proc(t: ^Target, from, to: string, value: base.Js_Value) {
	moved := base.js_value_clone(value, context.temp_allocator)
	write(t, from, nil)
	if read(t, to) == nil do write(t, to, moved)
}

@(private = "file")
ON_OFF := [?]Simple{{true, "on"}, {false, "off"}}

@(private = "file")
SUGGEST_FILTERED_TYPES := [?][2]string {
	{"method", "suggest.showMethods"},
	{"function", "suggest.showFunctions"},
	{"constructor", "suggest.showConstructors"},
	{"deprecated", "suggest.showDeprecated"},
	{"field", "suggest.showFields"},
	{"variable", "suggest.showVariables"},
	{"class", "suggest.showClasses"},
	{"struct", "suggest.showStructs"},
	{"interface", "suggest.showInterfaces"},
	{"module", "suggest.showModules"},
	{"property", "suggest.showProperties"},
	{"event", "suggest.showEvents"},
	{"operator", "suggest.showOperators"},
	{"unit", "suggest.showUnits"},
	{"value", "suggest.showValues"},
	{"constant", "suggest.showConstants"},
	{"enum", "suggest.showEnums"},
	{"enumMember", "suggest.showEnumMembers"},
	{"keyword", "suggest.showKeywords"},
	{"text", "suggest.showWords"},
	{"color", "suggest.showColors"},
	{"file", "suggest.showFiles"},
	{"reference", "suggest.showReferences"},
	{"folder", "suggest.showFolders"},
	{"typeParameter", "suggest.showTypeParameters"},
	{"snippet", "suggest.showSnippets"},
}

@(private = "file")
migrations := [?]Migration {
	{key = "wordWrap", simple = ON_OFF[:]},
	{key = "lineNumbers", simple = ON_OFF[:]},
	{key = "cursorBlinking", simple = {{"visible", "solid"}}},
	{key = "renderWhitespace", simple = {{true, "boundary"}, {false, "none"}}},
	{key = "renderLineHighlight", simple = {{true, "line"}, {false, "none"}}},
	{key = "acceptSuggestionOnEnter", simple = ON_OFF[:]},
	{key = "tabCompletion", simple = {{false, "off"}, {true, "onlySnippets"}}},
	{key = "autoIndent", simple = {{false, "advanced"}, {true, "full"}}},
	{key = "matchBrackets", simple = {{true, "always"}, {false, "never"}}},
	{key = "renderFinalNewline", simple = ON_OFF[:]},
	{key = "cursorSmoothCaretAnimation", simple = ON_OFF[:]},
	{key = "occurrencesHighlight", simple = {{true, "singleFile"}, {false, "off"}}},
	{key = "wordBasedSuggestions", simple = {{true, "matchingDocuments"}, {false, "off"}}},
	{key = "defaultColorDecorators", simple = {{true, "auto"}, {false, "never"}}},
	{key = "minimap.autohide", simple = {{true, "mouseover"}, {false, "none"}}},
	{key = "autoClosingBrackets", migrate = proc(value: base.Js_Value, t: ^Target) {
		if on, is_bool := value.(bool); !is_bool || on do return
		write(t, "autoClosingBrackets", "never")
		if read(t, "autoClosingQuotes") == nil do write(t, "autoClosingQuotes", "never")
		if read(t, "autoSurround") == nil do write(t, "autoSurround", "never")
	}},
	{key = "renderIndentGuides", migrate = proc(value: base.Js_Value, t: ^Target) {
		if value != nil do rename(t, "renderIndentGuides", "guides.indentation", !base.js_value_is_falsy(value))
	}},
	{key = "highlightActiveIndentGuide", migrate = proc(value: base.Js_Value, t: ^Target) {
		if value != nil do rename(t, "highlightActiveIndentGuide", "guides.highlightActiveIndentation", !base.js_value_is_falsy(value))
	}},
	{key = "suggest.filteredTypes", migrate = proc(value: base.Js_Value, t: ^Target) {
		types, is_object := value.(^base.Js_Object)
		if !is_object do return
		for entry in SUGGEST_FILTERED_TYPES {
			shown, is_bool := base.js_object_get(types, entry[0]).(bool)
			if is_bool && !shown && read(t, entry[1]) == nil do write(t, entry[1], false)
		}
		write(t, "suggest.filteredTypes", nil)
	}},
	{key = "quickSuggestions", migrate = proc(value: base.Js_Value, t: ^Target) {
		on, is_bool := value.(bool)
		if !is_bool do return
		new_value := base.js_object_create(context.temp_allocator)
		for name in ([?]string{"comments", "strings", "other"}) do base.js_object_set(new_value, name, on ? "on" : "off")
		write(t, "quickSuggestions", new_value)
	}},
	// Sticky Scroll
	{key = "experimental.stickyScroll.enabled", migrate = proc(value: base.Js_Value, t: ^Target) {
		if _, ok := value.(bool); ok do rename(t, "experimental.stickyScroll.enabled", "stickyScroll.enabled", value)
	}},
	{key = "experimental.stickyScroll.maxLineCount", migrate = proc(value: base.Js_Value, t: ^Target) {
		if _, ok := value.(f64); ok do rename(t, "experimental.stickyScroll.maxLineCount", "stickyScroll.maxLineCount", value)
	}},
	// Edit Context
	{key = "editor.experimentalEditContextEnabled", migrate = proc(value: base.Js_Value, t: ^Target) {
		if _, ok := value.(bool); ok do rename(t, "editor.experimentalEditContextEnabled", "editor.editContext", value)
	}},
	// Code Actions on Save
	{key = "codeActionsOnSave", migrate = proc(value: base.Js_Value, t: ^Target) {
		actions, is_object := value.(^base.Js_Object)
		if !is_object do return
		to_be_modified := false
		new_value := base.js_object_create(context.temp_allocator)
		cursor: base.Js_Map_Cursor
		for name, setting in base.js_map_next(&actions.props, &cursor) {
			if on, is_bool := setting.(bool); is_bool {
				to_be_modified = true
				base.js_object_set(new_value, name, on ? "explicit" : "never")
			} else {
				base.js_object_set(new_value, name, base.js_value_clone(setting, context.temp_allocator))
			}
		}
		if to_be_modified do write(t, "codeActionsOnSave", new_value)
	}},
	// Migrate Quick Fix Settings
	{key = "codeActionWidget.includeNearbyQuickfixes", migrate = proc(value: base.Js_Value, t: ^Target) {
		if _, ok := value.(bool); ok do rename(t, "codeActionWidget.includeNearbyQuickfixes", "codeActionWidget.includeNearbyQuickFixes", value)
	}},
	// Migrate the lightbulb settings
	{key = "lightbulb.enabled", migrate = proc(value: base.Js_Value, t: ^Target) {
		if on, ok := value.(bool); ok do write(t, "lightbulb.enabled", on ? nil : base.Js_Value("off"))
	}},
	// NES Code Shifting
	{key = "inlineSuggest.edits.codeShifting", migrate = proc(value: base.Js_Value, t: ^Target) {
		on, ok := value.(bool)
		if !ok do return
		write(t, "inlineSuggest.edits.codeShifting", nil)
		write(t, "inlineSuggest.edits.allowCodeShifting", on ? "always" : "never")
	}},
}

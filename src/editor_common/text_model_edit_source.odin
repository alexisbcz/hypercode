// Ported from vscode/src/vs/editor/common/textModelEditSource.ts (MIT)
package editor_common

import "base:runtime"
import "core:strings"

// A property of a source. Keys keep upstream's `$` prefixes, which grade how specific a property is.
Edit_Source_Prop :: struct {
	key:   string,
	value: string,
}

// Who made an edit. Sources with the same content are the same pointer and live forever, so events pass them freely.
// Main thread only.
Text_Model_Edit_Source :: struct {
	source: string,
	props:  []Edit_Source_Prop, // without the empty ones
}

Edit_Source_Cursor_Kind :: enum u8 {
	Composition_Type,
	Composition_End,
	Type,
	Paste,
	Cut,
	Execute_Commands,
	Execute_Command,
}

@(private = "file")
interned: map[string]^Text_Model_Edit_Source

// Keys and `source` must be constants. Values are copied.
@(private = "file")
intern :: proc(source: string, props: ..Edit_Source_Prop) -> ^Text_Model_Edit_Source {
	key := strings.builder_make(context.temp_allocator)
	strings.write_string(&key, source)
	count := 0
	for p in props {
		if p.value == "" do continue
		strings.write_byte(&key, 0)
		strings.write_string(&key, p.key)
		strings.write_byte(&key, 0)
		strings.write_string(&key, p.value)
		count += 1
	}
	if existing, ok := interned[strings.to_string(key)]; ok do return existing

	heap := runtime.heap_allocator()
	if interned.allocator.procedure == nil do interned.allocator = heap
	s := new(Text_Model_Edit_Source, heap)
	s.source = source
	s.props = make([]Edit_Source_Prop, count, heap)
	i := 0
	for p in props {
		if p.value == "" do continue
		s.props[i] = {p.key, strings.clone(p.value, heap)}
		i += 1
	}
	interned[strings.clone(strings.to_string(key), heap)] = s
	return s
}

// Borrowed. "" if the source does not have the property.
text_model_edit_source_get_prop :: proc(s: ^Text_Model_Edit_Source, key: string) -> string {
	for p in s.props do if p.key == key do return p.value
	return ""
}

text_model_edit_source_to_string :: proc(s: ^Text_Model_Edit_Source) -> string {return s.source}

// Borrowed.
text_model_edit_source_get_type :: proc(s: ^Text_Model_Edit_Source) -> string {
	switch s.source {
	case "cursor":
		return text_model_edit_source_get_prop(s, "kind")
	case "unknown":
		name := text_model_edit_source_get_prop(s, "name")
		return name if name != "" else "unknown"
	}
	return s.source
}

edit_sources_unknown :: proc(name := "") -> ^Text_Model_Edit_Source {
	return intern("unknown", {"name", name})
}

// The names are not kept, because nothing reads them and every pair would live forever.
edit_sources_rename :: proc() -> ^Text_Model_Edit_Source {return intern("rename")}

edit_sources_reload_from_disk :: proc() -> ^Text_Model_Edit_Source {return intern("reloadFromDisk")}

edit_sources_cursor :: proc(kind: Edit_Source_Cursor_Kind, detailed_source := "") -> ^Text_Model_Edit_Source {
	name: string
	switch kind {
	case .Composition_Type: name = "compositionType"
	case .Composition_End: name = "compositionEnd"
	case .Type: name = "type"
	case .Paste: name = "paste"
	case .Cut: name = "cut"
	case .Execute_Commands: name = "executeCommands"
	case .Execute_Command: name = "executeCommand"
	}
	return intern("cursor", {"kind", name}, {"detailedSource", detailed_source})
}

edit_sources_set_value :: proc() -> ^Text_Model_Edit_Source {return intern("setValue")}

edit_sources_eol_change :: proc() -> ^Text_Model_Edit_Source {return intern("eolChange")}

edit_sources_apply_edits :: proc() -> ^Text_Model_Edit_Source {return intern("applyEdits")}

edit_sources_snippet :: proc() -> ^Text_Model_Edit_Source {return intern("snippet")}

edit_sources_suggest :: proc(provider_id := Provider_Id{}) -> ^Text_Model_Edit_Source {
	return intern("suggest", {"$extensionId", provider_id.extension_id}, {"$extensionVersion", provider_id.extension_version}, {"$providerId", provider_id.provider_id})
}

edit_sources_code_action :: proc(kind: string, provider_id := Provider_Id{}) -> ^Text_Model_Edit_Source {
	return intern(
		"codeAction",
		{"$kind", kind},
		{"$extensionId", provider_id.extension_id},
		{"$extensionVersion", provider_id.extension_version},
		{"$providerId", provider_id.provider_id},
	)
}

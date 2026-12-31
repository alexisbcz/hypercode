// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/common.ts (MIT)
// Conversions between the types of the protocol and those of the editor.
//
// An answer that asks for nothing but plain values is converted by the procedures here. The ones that need the text of a
// document, commands or memory belong to Query, see query.odin.
package editor_lsp

import "base:runtime"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

// Everything of this package that outlives a call is allocated here, so that callbacks may run under any context.
@(private)
heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

range_to_text :: proc(r: ec.Range) -> lsp.Text_Range {
	return {r.start_line_number, r.start_column, r.end_line_number, r.end_column}
}

range_from_text :: proc(r: lsp.Text_Range) -> ec.Range {
	return {r.start_line_number, r.start_column, r.end_line_number, r.end_column}
}

position_to_text :: proc(p: ec.Position) -> lsp.Text_Position {
	return {p.line_number, p.column}
}

position_from_text :: proc(p: lsp.Text_Position) -> ec.Position {
	return {p.line_number, p.column}
}

@(private)
to_utf16_maybe :: proc(text: Maybe(string), allocator: runtime.Allocator) -> string16 {
	t := text.? or_else ""
	return base.string_to_utf16(t, allocator) if t != "" else ""
}

@(private)
to_utf16_list :: proc(list: Maybe([]string), allocator: runtime.Allocator) -> []string16 {
	items := list.? or_else nil
	if items == nil do return nil
	result := make([]string16, len(items), allocator)
	for item, i in items do result[i] = base.string_to_utf16(item, allocator)
	return result
}

// Text of a language server is untrusted: no commands, no HTML, no theme icons. Borrows.
untrusted_markdown :: proc(value: string) -> base.Markdown_String {
	return {value = value}
}

documentation_from_lsp :: proc(value: lsp.String_Or_Markup_Content) -> ec.Documentation {
	switch v in value {
	case string: return v
	case lsp.Markup_Content: return untrusted_markdown(v.value) if v.kind == .Markdown else v.value
	}
	return nil
}

// Allocated with `allocator`, an arena, unless borrowed.
hover_contents_from_lsp :: proc(contents: lsp.Hover_Contents, allocator: runtime.Allocator) -> []base.Markdown_String {
	code_block :: proc(language, value: string, allocator: runtime.Allocator) -> base.Markdown_String {
		return untrusted_markdown(base.append_escaped_markdown_code_block_fence(value, language, allocator))
	}
	// Plain text must not turn into Markdown.
	plain :: proc(text: string, allocator: runtime.Allocator) -> base.Markdown_String {
		m: base.Markdown_String
		m.allocator = allocator
		base.markdown_string_append_text(&m, text)
		return untrusted_markdown(m.value)
	}
	result := make([dynamic]base.Markdown_String, allocator)
	add :: proc(result: ^[dynamic]base.Markdown_String, m: base.Markdown_String) {
		if base.text_trim(m.value) != "" do append(result, m)
	}
	switch v in contents {
	case lsp.Markup_Content: add(&result, untrusted_markdown(v.value) if v.kind == .Markdown else plain(v.value, allocator))
	case string: add(&result, untrusted_markdown(v))
	case lsp.Hover_Contents_Options: if v.value != "" do add(&result, code_block(v.language, v.value, allocator))
	case []lsp.Marked_String:
		for item in v do switch m in item {
		case string: add(&result, untrusted_markdown(m))
		case lsp.Marked_Code: if m.value != "" do add(&result, code_block(m.language, m.value, allocator))
		}
	}
	return result[:]
}

symbol_kind_from_lsp :: proc(kind: lsp.Symbol_Kind) -> ec.Symbol_Kind {
	value := int(kind) - 1
	return ec.Symbol_Kind(value) if value >= 0 && value <= int(max(ec.Symbol_Kind)) else .File
}

symbol_tags_from_lsp :: proc(tags: Maybe([]lsp.Symbol_Tag), deprecated: Maybe(bool) = nil) -> (result: ec.Symbol_Tags) {
	for tag in tags.? or_else nil do if tag == .Deprecated do result += {.Deprecated}
	if deprecated.? or_else false do result += {.Deprecated}
	return
}

completion_item_kind_from_lsp :: proc(kind: Maybe(lsp.Completion_Item_Kind)) -> ec.Completion_Item_Kind {
	k, ok := kind.?
	if !ok do return .Property // the default of vscode's converter
	switch k {
	case .Text: return .Text
	case .Method: return .Method
	case .Function: return .Function
	case .Constructor: return .Constructor
	case .Field: return .Field
	case .Variable: return .Variable
	case .Class: return .Class
	case .Interface: return .Interface
	case .Module: return .Module
	case .Property: return .Property
	case .Unit: return .Unit
	case .Value: return .Value
	case .Enum: return .Enum
	case .Keyword: return .Keyword
	case .Snippet: return .Snippet
	case .Color: return .Color
	case .File: return .File
	case .Reference: return .Reference
	case .Folder: return .Folder
	case .Enum_Member: return .Enum_Member
	case .Constant: return .Constant
	case .Struct: return .Struct
	case .Event: return .Event
	case .Operator: return .Operator
	case .Type_Parameter: return .Type_Parameter
	}
	return .Property
}

document_highlight_kind_from_lsp :: proc(kind: Maybe(lsp.Document_Highlight_Kind)) -> ec.Document_Highlight_Kind {
	switch kind.? or_else .Text {
	case .Text:
	case .Read: return .Read
	case .Write: return .Write
	}
	return .Text
}

// ---------------------------------------------------------------------------------------------------------------------
// Selectors

// The client names the JSX variants and shell scripts as the protocol wants it; the editor has one language for both. The
// provider looks at the document again, so a wider selector does no harm.
@(private)
editor_language_id :: proc(protocol_id: string) -> (id: string, extension: string) {
	switch protocol_id {
	case "typescriptreact": return "typescript", "tsx"
	case "javascriptreact": return "javascript", "jsx"
	case "shellscript": return "shell", ""
	}
	return protocol_id, ""
}

// nil selects every document. A selector that only names notebook cells selects nothing. Borrows from the argument and
// `allocator`.
language_selector_from_lsp :: proc(selector: Maybe([]lsp.Document_Filter), allocator: runtime.Allocator) -> ec.Language_Selector {
	filters, ok := selector.?
	if !ok do return ec.Language_Filter{language = "*"}
	items := make([dynamic]ec.Language_Selector_Item, allocator)
	for filter in filters {
		f, is_text := filter.(lsp.Text_Document_Filter)
		if !is_text do continue
		protocol_language := f.language.? or_else ""
		if protocol_language == "" && f.scheme == nil && f.pattern == nil do continue
		item := ec.Language_Filter{scheme = f.scheme.? or_else ""}
		if pattern, has := f.pattern.?; has do item.pattern = pattern
		item.language, _ = editor_language_id(protocol_language)
		append(&items, item)
		// The editor may define the variant as a language of its own.
		if item.language != protocol_language {
			variant := item
			variant.language = protocol_language
			append(&items, variant)
		}
	}
	return items[:]
}

// ---------------------------------------------------------------------------------------------------------------------

@(private)
clone_strings :: proc(list: []string, allocator: runtime.Allocator) -> []string {
	if list == nil do return nil
	result := make([]string, len(list), allocator)
	for item, i in list do result[i] = strings.clone(item, allocator)
	return result
}

@(private)
delete_strings :: proc(list: []string, allocator: runtime.Allocator) {
	for item in list do delete(item, allocator)
	delete(list, allocator)
}

// The key under which a URI of a server and one of the editor are the same file.
@(private)
uri_key :: proc(uri: base.Uri, allocator: runtime.Allocator) -> string {
	return base.ext_uri_get_comparison_key(base.EXT_URI_BIASED_IGNORE_PATH_CASE, uri, allocator = allocator)
}

@(private)
parse_uri :: proc(text: string, allocator: runtime.Allocator) -> (uri: base.Uri, ok: bool) {
	uri, ok = base.uri_parse(text, true, allocator)
	return uri, ok && uri.scheme != ""
}

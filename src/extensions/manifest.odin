// The package.json of an extension. Ported from vscode/src/vs/platform/extensions/common/extensions.ts and extensionNls.ts (MIT)
package extensions

import "base:runtime"
import "core:strings"
import "hc:base"

MAX_MANIFEST :: 8 * 1024 * 1024

Untrusted_Support :: enum u8 {
	Unsupported, // not said: its code does not start in a folder that is not trusted
	Limited,
	Supported,
}

// Everything lives in the allocator of manifest_parse. Texts are those of package.nls.json already.
Manifest :: struct {
	id:           string, // "publisher.name", as it is written; compare with id_equal
	publisher:    string,
	name:         string,
	version:      string,
	display_name: string, // never empty
	description:  string,
	engine:       string, // engines.vscode
	main:         string, // the code for Node
	browser:      string, // the code for a browser
	icon:         string, // relative path; "" = none, or not usable
	license:      string,
	homepage:     string,
	repository:   string,
	categories:   []string,
	dependencies: []string, // ids that it needs
	pack:         []string, // ids that it brings along
	untrusted:    Untrusted_Support,
	preview:      bool,
	contributes:  ^base.Js_Object, // may be nil
	root:         ^base.Js_Object,
}

id_equal :: proc(a, b: string) -> bool {return strings.equal_fold(a, b)}

// "publisher.name" with nothing that would be special in a path or a URL.
id_is_valid :: proc(id: string) -> bool {
	dot := strings.index_byte(id, '.')
	return dot > 0 && dot + 1 < len(id) && len(id) <= 200 && plain_name(id) == id && id[dot + 1] != '.' && !strings.contains(id, "..")
}

// It has something that only runs in the extension host.
manifest_has_code :: proc(m: ^Manifest) -> bool {return m.main != "" || m.browser != ""}

// `nls` is the text of package.nls.json, or "". `problem` is for people; "" = fine.
manifest_parse :: proc(text, nls: string, allocator := context.allocator) -> (m: Manifest, problem: string) {
	root := parse_object(text, allocator)
	if root == nil do return {}, "The file package.json is not valid JSON."
	if texts := parse_object(nls) if nls != "" else nil; texts != nil do translate(root, texts, allocator)
	m.root = root
	m.publisher, m.name, m.version = text_of(root, "publisher"), text_of(root, "name"), text_of(root, "version")
	if m.publisher == "" || m.name == "" || m.version == "" do return {}, "The file package.json has no publisher, name or version."
	m.id = strings.concatenate({m.publisher, ".", m.name}, allocator)
	if strings.contains_rune(m.publisher, '.') || !id_is_valid(m.id) do return {}, "The publisher or the name in package.json has characters that are not allowed."
	if plain_version(m.version) == "" do return {}, "The version in package.json is not valid."
	m.display_name = text_of(root, "displayName")
	if m.display_name == "" do m.display_name = m.name
	m.description, m.main, m.browser = text_of(root, "description"), text_of(root, "main"), text_of(root, "browser")
	m.engine = text_of(object_of(root, "engines"), "vscode")
	m.license, m.homepage = text_of(root, "license"), text_of(root, "homepage")
	m.repository = text_of(root, "repository")
	if m.repository == "" do m.repository = text_of(object_of(root, "repository"), "url")
	if path, ok := resolve_in_package("", text_of(root, "icon")); ok do m.icon = strings.clone(path, allocator)
	m.categories = texts_of(root, "categories", allocator)
	m.dependencies, m.pack = ids_of(root, "extensionDependencies", allocator), ids_of(root, "extensionPack", allocator)
	m.preview = base.js_object_get(root, "preview").(bool) or_else false
	if untrusted := object_of(object_of(root, "capabilities"), "untrustedWorkspaces"); untrusted != nil do #partial switch v in base.js_object_get(untrusted, "supported") {
	case bool: m.untrusted = .Supported if v else .Unsupported
	case string: m.untrusted = .Limited if v == "limited" else .Unsupported
	}
	m.contributes = object_of(root, "contributes")
	return m, ""
}

@(private = "file")
ids_of :: proc(root: ^base.Js_Object, key: string, allocator: runtime.Allocator) -> []string {
	out := make([dynamic]string, allocator)
	for id in texts_of(root, key, allocator) do if id_is_valid(id) do append(&out, id)
	return out[:]
}

// Digits first, as in every semantic version, and nothing that is special in a path. "" = not valid.
@(private)
plain_version :: proc(version: string) -> string {
	if version == "" || version[0] < '0' || version[0] > '9' || len(version) > 80 do return ""
	return plain_name(version)
}

// Every "%key%" of the whole document, as VS Code does it.
@(private = "file")
translate :: proc(v: base.Js_Value, texts: ^base.Js_Object, allocator: runtime.Allocator) {
	#partial switch x in v {
	case ^base.Js_Object:
		cursor: base.Js_Map_Cursor
		for key, value in base.js_map_next(&x.props, &cursor) {
			if text, ok := value.(string); ok {
				if new := translated(texts, text); new != text do base.js_map_get_ptr(&x.props, key)^ = strings.clone(new, allocator)
			} else do translate(value, texts, allocator)
		}
	case ^base.Js_Array:
		for &value in x.items {
			if text, ok := value.(string); ok {
				if new := translated(texts, text); new != text do value = strings.clone(new, allocator)
			} else do translate(value, texts, allocator)
		}
	}
}

// VS Code extensions without any user interface: their manifests, the folder of the installed ones, .vsix files and the client of Open VSX.
// docs/EXTENSIONS.md has the rules. Written for Hypercode; behaviour follows vscode/src/vs/platform/{extensions,extensionManagement} (MIT).
package extensions

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "hc:base"

@(private)
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private)
joined :: proc(parts: ..string) -> string {return strings.concatenate(parts, context.temp_allocator)}

@(private)
text_of :: proc(o: ^base.Js_Object, key: string) -> string {return base.js_object_get(o, key).(string) or_else "" if o != nil else ""}

@(private)
object_of :: proc(o: ^base.Js_Object, key: string) -> ^base.Js_Object {return base.js_object_get(o, key).(^base.Js_Object) or_else nil if o != nil else nil}

@(private)
list_of :: proc(o: ^base.Js_Object, key: string) -> []base.Js_Value {
	list := base.js_object_get(o, key).(^base.Js_Array) or_else nil if o != nil else nil
	return list.items[:] if list != nil else nil
}

@(private)
texts_of :: proc(o: ^base.Js_Object, key: string, allocator: runtime.Allocator) -> []string {
	out := make([dynamic]string, allocator)
	for v in list_of(o, key) do if text, ok := v.(string); ok && text != "" do append(&out, strings.clone(text, allocator))
	return out[:]
}

// nil when the text is no JSON object, or has errors. Comments and commas at the end are fine.
parse_object :: proc(text: string, allocator := context.temp_allocator) -> ^base.Js_Object {
	errors := make([dynamic]base.Json_Parse_Error, context.temp_allocator)
	o, _ := base.json_parse(strings.trim_prefix(text, "\ufeff"), &errors, {allow_trailing_comma = true}, allocator).(^base.Js_Object)
	return o if len(errors) == 0 else nil
}

// `path` as seen from the folder of `from`, both from the root of a package. false when it leads out of it. In the temp allocator.
resolve_in_package :: proc(from, path: string) -> (out: string, ok: bool) {
	text, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	if text == "" || text[0] == '/' || text[0] == '~' || strings.contains_rune(text, ':') do return
	parts := make([dynamic]string, context.temp_allocator)
	add :: proc(parts: ^[dynamic]string, text: string) -> bool {
		rest := text
		for part in strings.split_iterator(&rest, "/") {
			switch part {
			case "", ".":
			case "..":
				if len(parts) == 0 do return false
				pop(parts)
			case: append(parts, part)
			}
		}
		return true
	}
	if slash := strings.last_index_byte(from, '/'); slash >= 0 && !add(&parts, from[:slash]) do return
	if !add(&parts, text) || len(parts) == 0 do return
	out = strings.join(parts[:], "/", context.temp_allocator)
	return out, relative_path_problem(out) == ""
}

// A name for a folder or file: letters, digits, and "._-" inside. In the temp allocator.
plain_name :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in text {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-': strings.write_rune(&b, c)
		case '.': if strings.builder_len(b) > 0 do strings.write_rune(&b, c)
		case: strings.write_rune(&b, '-')
		}
		if strings.builder_len(b) >= 100 do break
	}
	return strings.trim_right(strings.to_string(b), ".")
}

// "%key%" with the texts of a package.nls.json.
translated :: proc(texts: ^base.Js_Object, text: string) -> string {
	if texts == nil || len(text) < 3 || text[0] != '%' || text[len(text) - 1] != '%' do return text
	#partial switch v in base.js_object_get(texts, text[1:len(text) - 1]) {
	case string: return v
	case ^base.Js_Object: if message := text_of(v, "message"); message != "" do return message
	}
	return text
}

@(private = "file")
unique: u64

HIDDEN_PREFIX :: ".tmp-"

// A new entry of a folder that readers of the folder skip. In the temp allocator.
hidden_name :: proc(folder: string) -> string {
	return fmt.tprintf("%s/%s%x-%d", folder, HIDDEN_PREFIX, time.to_unix_nanoseconds(time.now()), sync.atomic_add(&unique, 1))
}

// Reads a plain file with a limit. false for links, folders and files that are too large.
@(private)
read_file :: proc(path: string, limit: i64, allocator := context.temp_allocator) -> (bytes: []u8, ok: bool) {
	info, err := os.lstat(path, context.temp_allocator)
	if err != nil || info.type != .Regular || info.size > limit do return
	data, read_err := os.read_entire_file(path, allocator)
	return data, read_err == nil
}

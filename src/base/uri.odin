// Ported from vscode/src/vs/base/common/uri.ts (MIT)
package base

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// Uniform Resource Identifier, https://tools.ietf.org/html/rfc3986. An immutable value with decoded components:
//
//	 foo://example.com:8042/over/there?name=ferret#nose
//	 scheme    authority       path       query   fragment
//
// Every procedure that returns a Uri allocates all five strings; free them with uri_destroy. Arguments are borrowed.
// Two uris are identical iff `==` holds. Use the procedures of resources.odin to compare resources.
Uri :: struct {
	scheme:    string,
	authority: string,
	path:      string,
	query:     string,
	fragment:  string,
}

Uri_Error :: enum u8 {
	None,
	Scheme_Is_Missing,
	Scheme_Contains_Illegal_Characters,
	Path_Must_Begin_With_Slash, // because there is an authority
	Path_Cannot_Begin_With_Two_Slashes, // because there is no authority
}

uri_clone :: proc(u: Uri, allocator := context.allocator) -> Uri {
	return {
		strings.clone(u.scheme, allocator),
		strings.clone(u.authority, allocator),
		strings.clone(u.path, allocator),
		strings.clone(u.query, allocator),
		strings.clone(u.fragment, allocator),
	}
}

uri_destroy :: proc(u: Uri, allocator := context.allocator) {
	delete(u.scheme, allocator)
	delete(u.authority, allocator)
	delete(u.path, allocator)
	delete(u.query, allocator)
	delete(u.fragment, allocator)
}

uri_validate :: proc(u: Uri, strict := false) -> Uri_Error {
	if u.scheme == "" && strict do return .Scheme_Is_Missing
	for i in 0 ..< len(u.scheme) {
		c := u.scheme[i]
		if text_is_word_char(u32(c)) || i > 0 && (c == '+' || c == '-' || c == '.') do continue
		return .Scheme_Contains_Illegal_Characters
	}
	if u.path != "" {
		if u.authority != "" {
			if u.path[0] != '/' do return .Path_Must_Begin_With_Slash
		} else if strings.has_prefix(u.path, "//") {
			return .Path_Cannot_Begin_With_Two_Slashes
		}
	}
	return .None
}

uri_error_message :: proc(err: Uri_Error, u: Uri, allocator := context.allocator) -> string {
	switch err {
	case .None:
	case .Scheme_Is_Missing:
		return fmt.aprintf(
			`[UriError]: Scheme is missing: {{scheme: "", authority: "%s", path: "%s", query: "%s", fragment: "%s"}}`,
			u.authority, u.path, u.query, u.fragment, allocator = allocator,
		)
	case .Scheme_Contains_Illegal_Characters:
		first, index, total, units := rune(0), 0, 0, 0
		for r in u.scheme {
			if !text_is_word_char(u32(r)) && r != '+' && r != '.' && r != '-' {
				if total == 0 do first, index = r, units
				total += 1
			}
			units += 2 if r >= 0x10000 else 1
		}
		if total == 0 {
			return fmt.aprintf("[UriError]: Scheme contains illegal characters. (len:%d)", units, allocator = allocator)
		}
		return fmt.aprintf(
			"[UriError]: Scheme contains illegal characters. Found '%r' at index %d (%d total) (len:%d)",
			first, index, total, units, allocator = allocator,
		)
	case .Path_Must_Begin_With_Slash:
		return strings.clone(`[UriError]: If a URI contains an authority component, then the path component must either be empty or begin with a slash ("/") character`, allocator)
	case .Path_Cannot_Begin_With_Two_Slashes:
		return strings.clone(`[UriError]: If a URI does not contain an authority component, then the path cannot begin with two slash characters ("//")`, allocator)
	}
	return ""
}

// Builds a uri from decoded components, as `URI.from` and the constructor do. Unless `strict`, a missing scheme becomes
// `file`. If `ok` is false, upstream throws: the returned uri then holds the rejected components (still owned by the
// caller), and uri_validate tells what is wrong with them.
uri_from :: proc(
	scheme: string,
	authority := "",
	path := "",
	query := "",
	fragment := "",
	strict := false,
	allocator := context.allocator,
) -> (uri: Uri, ok: bool) #optional_ok {
	fixed := "file" if scheme == "" && !strict else scheme
	owned_path: string
	switch fixed {
	case "https", "http", "file":
		// The slash is our default base, see https://tools.ietf.org/html/rfc3986#section-5.1.4
		if path == "" do owned_path = strings.clone("/", allocator)
		else if path[0] != '/' do owned_path = strings.concatenate({"/", path}, allocator)
		else do owned_path = strings.clone(path, allocator)
	case:
		owned_path = strings.clone(path, allocator)
	}
	uri = {
		strings.clone(fixed, allocator),
		strings.clone(authority, allocator),
		owned_path,
		strings.clone(query, allocator),
		strings.clone(fragment, allocator),
	}
	return uri, uri_validate(uri, strict) == .None
}

// The path in the file system: handles UNC paths and lower-cases the drive letter unless `keep_drive_letter_casing`. The separator is "/"
// on every system, unlike upstream: the Windows files convert paths when they call the system (docs/PLATFORMS.md). Not for display.
uri_to_fs_path :: proc(u: Uri, keep_drive_letter_casing := false, allocator := context.allocator) -> string {
	value: string
	if u.authority != "" && len(u.path) > 1 && u.scheme == "file" {
		value = strings.concatenate({"//", u.authority, u.path}, allocator) // unc path: file://shares/c$/far/boo
	} else if len(u.path) >= 3 && u.path[0] == '/' && is_ascii_letter(u.path[1]) && u.path[2] == ':' {
		value = strings.clone(u.path[1:], allocator) // windows drive letter: file:///c:/far/boo
		if !keep_drive_letter_casing do (transmute([]u8)value)[0] |= 0x20
	} else {
		value = strings.clone(u.path, allocator)
	}
	return value
}

// `uri.fsPath`
uri_fs_path :: proc(u: Uri, allocator := context.allocator) -> string {
	return uri_to_fs_path(u, false, allocator)
}

// nil keeps the component, "" clears it (upstream: null or "").
Uri_Change :: struct {
	scheme, authority, path, query, fragment: Maybe(string),
}

// Always returns a new uri, also if nothing changes. For `ok` see uri_from.
uri_with :: proc(u: Uri, change: Uri_Change, allocator := context.allocator) -> (uri: Uri, ok: bool) #optional_ok {
	next := Uri {
		change.scheme.? or_else u.scheme,
		change.authority.? or_else u.authority,
		change.path.? or_else u.path,
		change.query.? or_else u.query,
		change.fragment.? or_else u.fragment,
	}
	if next == u do return uri_clone(u, allocator), true
	return uri_from(next.scheme, next.authority, next.path, next.query, next.fragment, false, allocator)
}

// Creates a uri from a string, e.g. `http://www.example.com/some/path`, `file:///usr/home`, or `scheme:with/path`.
// For `ok` see uri_from.
uri_parse :: proc(value: string, strict := false, allocator := context.allocator) -> (uri: Uri, ok: bool) #optional_ok {
	// ^(([^:/?#]+?):)?(\/\/([^/?#]*))?([^?#]*)(\?([^#]*))?(#(.*))?
	rest := value
	scheme, authority, path, query, fragment: string
	if i := strings.index_any(rest, ":/?#"); i > 0 && rest[i] == ':' do scheme, rest = rest[:i], rest[i + 1:]
	if strings.has_prefix(rest, "//") {
		rest = rest[2:]
		i := strings.index_any(rest, "/?#")
		if i < 0 do i = len(rest)
		authority, rest = rest[:i], rest[i:]
	}
	{
		i := strings.index_any(rest, "?#")
		if i < 0 do i = len(rest)
		path, rest = rest[:i], rest[i:]
	}
	if strings.has_prefix(rest, "?") {
		i := strings.index_byte(rest, '#')
		if i < 0 do i = len(rest)
		query, rest = rest[1:i], rest[i:]
	}
	if strings.has_prefix(rest, "#") {
		fragment = rest[1:]
		if i := strings.index_any(fragment, "\n\r\u2028\u2029"); i >= 0 do fragment = fragment[:i] // where `.` stops
	}
	return uri_from(
		scheme,
		percent_decode(authority),
		percent_decode(path),
		percent_decode(query),
		percent_decode(fragment),
		strict,
		allocator,
	)
}

// Creates a uri from a file system path, e.g. `c:\my\files`, `/usr/home`, or `\\server\share\some\path`. Unlike uri_parse
// it takes `#` and `?` literally. For `ok` see uri_from; only a path that starts with four slashes fails.
uri_file :: proc(path: string, allocator := context.allocator) -> (uri: Uri, ok: bool) #optional_ok {
	path := path
	when IS_WINDOWS {
		path, _ = strings.replace_all(path, "\\", "/", context.temp_allocator)
	}
	authority := ""
	// An authority as used in UNC shares, or the path as given.
	if strings.has_prefix(path, "//") {
		if i := strings.index_byte(path[2:], '/'); i < 0 do authority, path = path[2:], "/"
		else do authority, path = path[2:2 + i], path[2 + i:]
	}
	return uri_from("file", authority, path, allocator = allocator)
}

// "file://" and an absolute path as it is, without any escapes, for the addresses of pictures.
file_url :: proc(path: string, allocator := context.allocator) -> string {
	when IS_WINDOWS {
		if strings.has_prefix(path, "//") do return strings.concatenate({"file:", path}, allocator)
		if !strings.has_prefix(path, "/") do return strings.concatenate({"file:///", path}, allocator)
	}
	return strings.concatenate({"file://", path}, allocator)
}

// Joins path fragments to the path and normalizes the result. The uri must have a path.
uri_join_path :: proc(u: Uri, fragments: ..string, allocator := context.allocator) -> (uri: Uri, ok: bool) #optional_ok {
	assert(u.path != "", "[UriError]: cannot call joinPath on URI without path")
	parts := make([]string, len(fragments) + 1, context.temp_allocator)
	copy(parts[1:], fragments)
	when IS_WINDOWS {
		if u.scheme == "file" {
			parts[0] = uri_to_fs_path(u, true, context.temp_allocator)
			joined := uri_file(win32_join(..parts, allocator = context.temp_allocator), context.temp_allocator)
			return uri_with(u, {path = joined.path}, allocator)
		}
	}
	parts[0] = u.path
	return uri_with(u, {path = posix_join(..parts, allocator = context.temp_allocator)}, allocator)
}

// The external form; uri_parse of it gives an equal uri. Not for display, except with `skip_encoding`, which only
// encodes `#` and `?`.
uri_to_string :: proc(u: Uri, skip_encoding := false, allocator := context.allocator) -> string {
	out := strings.builder_make(allocator)
	encode :: proc(out: ^strings.Builder, s: string, skip_encoding, is_path, is_authority: bool) {
		if skip_encoding do encode_minimal(out, s)
		else do encode_component(out, s, is_path, is_authority)
	}

	if u.scheme != "" {
		strings.write_string(&out, u.scheme)
		strings.write_byte(&out, ':')
	}
	if u.authority != "" || u.scheme == "file" do strings.write_string(&out, "//")
	if u.authority != "" {
		authority := u.authority
		if at := strings.index_byte(authority, '@'); at >= 0 {
			userinfo := authority[:at]
			authority = authority[at + 1:]
			if colon := strings.index_byte(userinfo, ':'); colon < 0 {
				encode(&out, userinfo, skip_encoding, false, false)
			} else {
				encode(&out, userinfo[:colon], skip_encoding, false, false)
				strings.write_byte(&out, ':')
				encode(&out, userinfo[colon + 1:], skip_encoding, false, false)
			}
			strings.write_byte(&out, '@')
		}
		authority = text_to_lower_case(authority, context.temp_allocator)
		if colon := strings.last_index_byte(authority, ':'); colon < 0 {
			encode(&out, authority, skip_encoding, false, true)
		} else {
			encode(&out, authority[:colon], skip_encoding, false, true)
			strings.write_string(&out, authority[colon:])
		}
	}
	if u.path != "" {
		path := u.path
		// Lower-case windows drive letters in /C:/fff or C:/fff. HTTP paths are case-sensitive, even when their first
		// segment resembles a drive letter.
		at := 1 if path[0] == '/' && len(path) >= 3 && path[2] == ':' else 0
		if len(path) >= at + 2 && path[at + 1] == ':' && path[at] >= 'A' && path[at] <= 'Z' &&
		   !strings.equal_fold(u.scheme, "http") && !strings.equal_fold(u.scheme, "https") {
			path = strings.clone(path, context.temp_allocator)
			(transmute([]u8)path)[at] += 32
		}
		encode(&out, path, skip_encoding, true, false)
	}
	if u.query != "" {
		strings.write_byte(&out, '?')
		encode(&out, u.query, skip_encoding, false, false)
	}
	if u.fragment != "" {
		strings.write_byte(&out, '#')
		if skip_encoding do strings.write_string(&out, u.fragment)
		else do encode_component(&out, u.fragment, false, false)
	}
	return strings.to_string(out)
}

@(private = "file")
is_ascii_letter :: proc(c: u8) -> bool {return c | 0x20 >= 'a' && c | 0x20 <= 'z'}

@(private = "file")
encode_component :: proc(out: ^strings.Builder, s: string, is_path, is_authority: bool) {
	HEX := "0123456789ABCDEF"
	for c in transmute([]u8)s {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '.', '_', '~':
			strings.write_byte(out, c)
			continue
		case '/':
			if is_path {
				strings.write_byte(out, c)
				continue
			}
		case '[', ']', ':':
			if is_authority {
				strings.write_byte(out, c)
				continue
			}
		}
		strings.write_byte(out, '%')
		strings.write_byte(out, HEX[c >> 4])
		strings.write_byte(out, HEX[c & 15])
	}
}

@(private = "file")
encode_minimal :: proc(out: ^strings.Builder, s: string) {
	for c in transmute([]u8)s {
		switch c {
		case '#': strings.write_string(out, "%23")
		case '?': strings.write_string(out, "%3F")
		case: strings.write_byte(out, c)
		}
	}
}

@(private = "file")
hex_digit :: proc(c: u8) -> int {
	switch c {
	case '0' ..= '9': return int(c - '0')
	case 'a' ..= 'f': return int(c - 'a') + 10
	case 'A' ..= 'F': return int(c - 'A') + 10
	}
	return -1
}

// Decodes each run of %XX, where X is a letter or digit. As much of the end of a run as forms valid UTF-8 is decoded, the
// part before it stays as it is.
@(private = "file")
percent_decode :: proc(s: string) -> string {
	if strings.index_byte(s, '%') < 0 do return s
	is_escape :: proc(s: string) -> bool {
		return len(s) >= 3 && s[0] == '%' && s[1] < 0x80 && s[2] < 0x80 && s[1] != '_' && s[2] != '_' &&
			text_is_word_char(u32(s[1])) && text_is_word_char(u32(s[2]))
	}
	out := strings.builder_make(0, len(s), context.temp_allocator)
	for i := 0; i < len(s); {
		if !is_escape(s[i:]) {
			strings.write_byte(&out, s[i])
			i += 1
			continue
		}
		end := i
		for is_escape(s[end:]) do end += 3
		bytes := make([]u8, (end - i) / 3, context.temp_allocator)
		start := 0 // escapes from here on are hexadecimal
		for &b, k in bytes {
			hi, lo := hex_digit(s[i + 3 * k + 1]), hex_digit(s[i + 3 * k + 2])
			if hi < 0 || lo < 0 do start = k + 1
			else do b = u8(hi << 4 | lo)
		}
		for start < len(bytes) && !utf8.valid_string(string(bytes[start:])) do start += 1
		strings.write_string(&out, s[i:i + 3 * start])
		strings.write_bytes(&out, bytes[start:])
		i = end
	}
	return strings.to_string(out)
}

// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/{debugANSIHandling,linkDetector}.ts (MIT).
// Text of an adapter or a program on its way to the screen: ANSI styles and links. It only ever becomes text nodes; colors are numbers
// that this file turns into CSS, and a link opens after a Cmd+click, for http(s) in the browser and for files in the editor.
package wb_debug

import "core:fmt"
import "core:os"
import "core:strings"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

@(private)
Ansi_Color :: union {
	u8, // of the 16 colors of the theme
	[3]u8,
}

@(private)
Ansi_Flag :: enum u8 {
	Bold,
	Dim,
	Italic,
	Underline,
	Double_Underline,
	Blink,
	Rapid_Blink,
	Hidden,
	Strike_Through,
	Overline,
	Superscript,
	Subscript,
	Inverse,
}

@(private)
Ansi_Style :: struct {
	fg, bg, line: Ansi_Color,
	flags:        bit_set[Ansi_Flag;u16],
	font:         u8, // 1-10
}

@(private = "file")
FLAG_CLASSES := [Ansi_Flag]string {
	.Bold             = "code-bold",
	.Dim              = "code-dim",
	.Italic           = "code-italic",
	.Underline        = "code-underline",
	.Double_Underline = "code-double-underline",
	.Blink            = "code-blink",
	.Rapid_Blink      = "code-rapid-blink",
	.Hidden           = "code-hidden",
	.Strike_Through   = "code-strike-through",
	.Overline         = "code-overline",
	.Superscript      = "code-superscript",
	.Subscript        = "code-subscript",
	.Inverse          = "",
}

// The length of the escape sequence at the start of `s`, and the parameters when it sets a style.
@(private = "file")
sequence :: proc(s: string) -> (length: int, parameters: string, is_style: bool) {
	if len(s) < 2 || s[0] != 0x1b do return 0, "", false
	switch s[1] {
	case '[':
		for i in 2 ..< len(s) {
			if s[i] >= 0x40 && s[i] <= 0x7e do return i + 1, s[2:i], s[i] == 'm'
			if s[i] < 0x20 || s[i] > 0x3f do return 0, "", false
		}
		return 0, "", false
	case ']', 'P', '_', '^':
		for i in 2 ..< len(s) {
			if s[i] == 0x07 do return i + 1, "", false
			if s[i] == 0x1b && i + 1 < len(s) && s[i + 1] == '\\' do return i + 2, "", false
		}
		return 0, "", false
	case 0x20 ..= 0x2f: return min(3, len(s)), "", false
	case 0x30 ..= 0x7e: return 2, "", false
	}
	return 0, "", false
}

// The text without escape sequences.
@(private)
ansi_plain :: proc(text: string) -> string {
	if strings.index_byte(text, 0x1b) < 0 do return text
	b := strings.builder_make(0, len(text), context.temp_allocator)
	for i := 0; i < len(text); {
		if text[i] == 0x1b {
			n, _, _ := sequence(text[i:])
			i += max(n, 1)
			continue
		}
		strings.write_byte(&b, text[i])
		i += 1
	}
	return strings.to_string(b)
}

@(private = "file")
color_of :: proc(codes: []int, i: ^int) -> Ansi_Color {
	if i^ + 1 >= len(codes) do return nil
	i^ += 1
	switch codes[i^] {
	case 2:
		if i^ + 3 >= len(codes) {
			i^ = len(codes)
			return nil
		}
		c := [3]u8{u8(clamp(codes[i^ + 1], 0, 255)), u8(clamp(codes[i^ + 2], 0, 255)), u8(clamp(codes[i^ + 3], 0, 255))}
		i^ += 3
		return c
	case 5:
		if i^ + 1 >= len(codes) do return nil
		i^ += 1
		n := codes[i^]
		switch {
		case n < 0 || n > 255: return nil
		case n < 16: return u8(n)
		case n < 232:
			n -= 16
			level :: proc(v: int) -> u8 {return u8(v * 51)}
			return [3]u8{level(n / 36), level(n / 6 % 6), level(n % 6)}
		}
		grey := u8((n - 232) * 255 / 23)
		return [3]u8{grey, grey, grey}
	}
	return nil
}

@(private = "file")
apply_codes :: proc(style: ^Ansi_Style, parameters: string) {
	codes := make([dynamic]int, context.temp_allocator)
	n := 0
	for c in transmute([]u8)parameters {
		switch c {
		case '0' ..= '9': n = min(n * 10 + int(c - '0'), 100_000)
		case ';', ':':
			append(&codes, n)
			n = 0
		case: return // not one that we know
		}
	}
	append(&codes, n)
	for i := 0; i < len(codes); i += 1 {
		c := codes[i]
		switch c {
		case 0: style^ = {}
		case 1: style.flags = style.flags - {.Dim} + {.Bold}
		case 2: style.flags = style.flags - {.Bold} + {.Dim}
		case 3: style.flags += {.Italic}
		case 4: style.flags = style.flags - {.Double_Underline} + {.Underline}
		case 5: style.flags = style.flags - {.Rapid_Blink} + {.Blink}
		case 6: style.flags = style.flags - {.Blink} + {.Rapid_Blink}
		case 7: style.flags += {.Inverse}
		case 8: style.flags += {.Hidden}
		case 9: style.flags += {.Strike_Through}
		case 10: style.font = 0
		case 11 ..= 20: style.font = u8(c - 10)
		case 21: style.flags = style.flags - {.Underline} + {.Double_Underline}
		case 22: style.flags -= {.Bold, .Dim}
		case 23: style.flags -= {.Italic}
		case 24: style.flags -= {.Underline, .Double_Underline}
		case 25: style.flags -= {.Blink, .Rapid_Blink}
		case 27: style.flags -= {.Inverse}
		case 28: style.flags -= {.Hidden}
		case 29: style.flags -= {.Strike_Through}
		case 30 ..= 37: style.fg = u8(c - 30)
		case 38: style.fg = color_of(codes[:], &i)
		case 39: style.fg = nil
		case 40 ..= 47: style.bg = u8(c - 40)
		case 48: style.bg = color_of(codes[:], &i)
		case 49: style.bg = nil
		case 53: style.flags += {.Overline}
		case 55: style.flags -= {.Overline}
		case 58: style.line = color_of(codes[:], &i)
		case 59: style.line = nil
		case 73: style.flags = style.flags - {.Subscript} + {.Superscript}
		case 74: style.flags = style.flags - {.Superscript} + {.Subscript}
		case 75: style.flags -= {.Superscript, .Subscript}
		case 90 ..= 97: style.fg = u8(c - 90 + 8)
		case 100 ..= 107: style.bg = u8(c - 100 + 8)
		}
	}
}

@(private = "file")
NAMES := [16]string {
	"ansiBlack", "ansiRed", "ansiGreen", "ansiYellow", "ansiBlue", "ansiMagenta", "ansiCyan", "ansiWhite",
	"ansiBrightBlack", "ansiBrightRed", "ansiBrightGreen", "ansiBrightYellow", "ansiBrightBlue", "ansiBrightMagenta", "ansiBrightCyan", "ansiBrightWhite",
}

@(private = "file")
css_color :: proc(c: Ansi_Color) -> string {
	switch v in c {
	case u8: return fmt.tprintf("var(--vscode-terminal-%s)", NAMES[v & 15])
	case [3]u8: return fmt.tprintf("rgb(%d, %d, %d)", v.r, v.g, v.b)
	}
	return ""
}

@(private = "file")
styled :: proc(parent: ^dom.Node, style: Ansi_Style) -> ^dom.Element {
	el := wb.sh_append(parent, "", "span")
	for f in style.flags do if FLAG_CLASSES[f] != "" do dom.add_class(el, FLAG_CLASSES[f])
	if style.font != 0 do dom.add_class(el, fmt.tprintf("code-font-%d", style.font))
	fg, bg := css_color(style.fg), css_color(style.bg)
	if .Inverse in style.flags {
		fg, bg = bg, fg
		if fg == "" do fg = "var(--vscode-panel-background, var(--vscode-editor-background))"
		if bg == "" do bg = "var(--vscode-debugConsole-infoForeground, var(--vscode-foreground))"
	}
	if fg != "" do dom.style_set_property(el, "color", fg)
	if bg != "" do dom.style_set_property(el, "background-color", bg)
	if line := css_color(style.line); line != "" do dom.style_set_property(el, "text-decoration-color", line)
	return el
}

// Appends the text with its styles and links, and returns the style that holds after it.
@(private)
ansi_append :: proc(parent: ^dom.Node, text: string, start := Ansi_Style{}, links := true) -> Ansi_Style {
	style := start
	b := strings.builder_make(context.temp_allocator)
	flush :: proc(parent: ^dom.Node, b: ^strings.Builder, style: Ansi_Style, links: bool) {
		s := strings.to_string(b^)
		if s == "" do return
		target := parent if style == {} else styled(parent, style)
		if links do links_append(target, s)
		else do dom.append_text(target, text16(s))
		strings.builder_reset(b)
	}
	for i := 0; i < len(text); {
		if text[i] == 0x1b {
			n, parameters, is_style := sequence(text[i:])
			if is_style {
				flush(parent, &b, style, links)
				apply_codes(&style, parameters)
			}
			i += max(n, 1)
			continue
		}
		if text[i] != '\r' || (i + 1 < len(text) && text[i + 1] != '\n') do strings.write_byte(&b, text[i] if text[i] != '\r' else '\n')
		i += 1
	}
	flush(parent, &b, style, links)
	return style
}

// ---- Links

@(private = "file")
Found :: struct {
	start, end:   int,
	path_end:     int, // of the part without line and column; 0 = a URL
	line, column: int,
}

@(private = "file")
MAX_LINKED :: 2000 // bytes of one line that are looked at

@(private = "file")
ends_link :: proc(c: u8) -> bool {
	switch c {
	case 0 ..= ' ', '"', '\'', '`', '<', '>', '|', '*', '(', ')', '[', ']', '{', '}', ',', ';': return true
	}
	return false
}

// The next word that looks like a URL or like a path with an extension.
@(private = "file")
find_link :: proc(s: string, from: int) -> (f: Found, ok: bool) {
	i := from
	for i < len(s) {
		for i < len(s) && ends_link(s[i]) do i += 1
		start := i
		is_url := strings.has_prefix(s[i:], "http://") || strings.has_prefix(s[i:], "https://")
		for i < len(s) && (!ends_link(s[i]) || (is_url && (s[i] == '(' || s[i] == ')' || s[i] == ',' || s[i] == ';'))) do i += 1
		if start == i do break
		end := i
		for end > start && (s[end - 1] == '.' || s[end - 1] == ':' || s[end - 1] == '!' || s[end - 1] == '?' || (is_url && s[end - 1] == ',')) do end -= 1
		if is_url {
			word := s[start:end]
			if strings.has_suffix(word, ")") && strings.count(word, "(") < strings.count(word, ")") do end -= 1
			if end - start > 8 do return {start = start, end = end}, true
			continue
		}
		// path:line:column, path(line,column) ends at the bracket and has no place
		at, numbers, digits := end, [2]int{}, 0
		for digits < 2 {
			k := at
			n, scale := 0, 1
			for k > start && s[k - 1] >= '0' && s[k - 1] <= '9' && scale <= 100_000_000 {
				n += int(s[k - 1] - '0') * scale
				scale *= 10
				k -= 1
			}
			if k == at || k == start || s[k - 1] != ':' do break
			numbers[digits] = n
			digits += 1
			at = k - 1
		}
		path := s[start:at]
		slash, dot := strings.last_index_byte(path, '/'), strings.last_index_byte(path, '.')
		has_extension := dot > slash + 1 && dot + 1 < len(path) && len(path) - dot <= 12
		if !has_extension || strings.contains(path, "://") || (slash < 0 && digits == 0) do continue
		f = {start = start, end = end, path_end = at}
		if digits == 1 do f.line = numbers[0]
		if digits == 2 do f.line, f.column = numbers[1], numbers[0]
		return f, true
	}
	return {}, false
}

// Appends the text; what looks like a link gets an element. Nothing is looked up on the disk before the click.
@(private)
links_append :: proc(parent: ^dom.Node, text: string) {
	done := 0
	limit := min(len(text), 64 * MAX_LINKED)
	for at := 0; at < limit; {
		end := strings.index_byte(text[at:limit], '\n')
		end = limit if end < 0 else at + end
		if end - at <= MAX_LINKED do for from := at; from < end; {
			f, ok := find_link(text[:end], from)
			if !ok do break
			from = f.end
			if f.start > done do dom.append_text(parent, text16(text[done:f.start]))
			a := wb.sh_append(parent, "debug-link", "span")
			dom.append_text(a, text16(text[f.start:f.end]))
			if f.path_end == 0 do dom.dataset_set(a, "url", text[f.start:f.end])
			else {
				dom.dataset_set(a, "path", text[f.start:f.path_end])
				dom.dataset_set(a, "line", fmt.tprint(f.line))
				dom.dataset_set(a, "column", fmt.tprint(f.column))
			}
			done = f.end
		}
		at = end + 1
	}
	if done < len(text) do dom.append_text(parent, text16(text[done:]))
}

// For a click on something that ansi_append or links_append made. True when it was a link.
@(private)
link_clicked :: proc(w: ^wb.Workbench, folder: ^platform.Workspace_Folder, e: ^dom.Event) -> bool {
	if !e.meta_key do return false
	el: ^dom.Element
	for n := e.target; n != nil && el == nil; n = n.parent {
		if n.kind == .Element && dom.has_class(n, "debug-link") do el = n
	}
	if el == nil do return false
	dom.prevent_default(e)
	dom.stop_propagation(e)
	if url, ok := dom.dataset_get(el, "url"); ok {
		if strings.has_prefix(url, "http://") || strings.has_prefix(url, "https://") do base.promise_release(platform.opener_service_open(w.services.opener, url, {from_user_gesture = true, open_external = true}))
		return true
	}
	path, ok := dom.dataset_get(el, "path")
	if !ok do return true
	path = strings.clone(path, context.temp_allocator)
	line, column := int_of(dom.dataset_get(el, "line")), int_of(dom.dataset_get(el, "column"))
	candidates := make([dynamic]string, context.temp_allocator)
	if strings.has_prefix(path, "/") do append(&candidates, path)
	else if strings.has_prefix(path, "~/") do append(&candidates, base.posix_join(os.get_env("HOME", context.temp_allocator), path[2:]))
	else {
		if folder != nil do append(&candidates, base.posix_join(base.uri_fs_path(folder.uri, context.temp_allocator), path))
		for f in w.workspace.folders do append(&candidates, base.posix_join(base.uri_fs_path(f.uri, context.temp_allocator), path))
	}
	for file in candidates do if os.is_file(file) {
		range: Maybe(ec.Range)
		if line > 0 do range = ec.Range{line, max(column, 1), line, max(column, 1)}
		open_at(w, base.uri_file(file, context.temp_allocator), range, {})
		return true
	}
	notify(w, .Info, fmt.tprintf("The file '%s' does not exist.", clipped(path, 300)))
	return true
}

// The style that holds after the text.
@(private)
ansi_after :: proc(text: string, start: Ansi_Style) -> Ansi_Style {
	style := start
	for i := 0; i < len(text); {
		if text[i] != 0x1b {
			next := strings.index_byte(text[i:], 0x1b)
			if next < 0 do break
			i += next
		}
		n, parameters, is_style := sequence(text[i:])
		if is_style do apply_codes(&style, parameters)
		i += max(n, 1)
	}
	return style
}

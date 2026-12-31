// Ported from pierre/packages/words/html/{render,types}.ts (Apache-2.0)
package words

import "core:strings"

// Formatted HTML for copy and export: the final markup of the HTML renderer, with element
// filters, a URL hook, code plugins, and element hooks. Hooks and plugins are trusted code.

Code_Options :: struct {
	// Code lines, each ending with LF. For a renderer, the last line of an open fence has no LF
	// while it is still being written.
	code:       string,
	// The first word of the info string, or `text` when it has none.
	language:   string,
	// The rest of the info string after the language, trimmed.
	meta:       string,
	incomplete: bool,
}

// Returns escaped HTML for the inside of `<code>`, or false for plain text. The strings in
// `options` are borrowed during the call; allocate the result with `allocator`.
Code_Highlighter :: struct {
	data:      rawptr,
	highlight: proc(
		data: rawptr,
		options: Code_Options,
		allocator := context.allocator,
	) -> (
		html: string,
		ok: bool,
	),
}

// Returns HTML for a code block, or false to show the code.
Code_Renderer :: struct {
	languages: []string,
	// Show the output in the code block frame, with its header and buttons.
	frame:     bool,
	data:      rawptr,
	render:    proc(
		data: rawptr,
		options: Code_Options,
		allocator := context.allocator,
	) -> (
		html: string,
		ok: bool,
	),
}

// Takes and returns the HTML of each generated `tag` element, inner elements first. The tag
// `inlineCode` stands for code outside `<pre>`; the hook of `code` then sees only the rest.
Element_Hook :: struct {
	tag:    string,
	data:   rawptr,
	render: proc(data: rawptr, html: string, allocator := context.allocator) -> string,
}

Url_Kind :: enum {
	Href,
	Src,
}

// Changes a link or image URL before it is checked, or drops it with false.
Url_Hook :: struct {
	data:      rawptr,
	transform: proc(
		data: rawptr,
		url: string,
		kind: Url_Kind,
		allocator := context.allocator,
	) -> (
		result: string,
		ok: bool,
	),
}

Html_Options :: struct {
	using options:       Options, // raw HTML is dropped unless `allowed` or `escape_html` is set
	active:              bool, // the stream is active, so an open fence shows as incomplete
	no_line_numbers:     bool,
	no_copy_button:      bool,
	no_download_button:  bool,
	hooks:               []Element_Hook,
	highlighter:         Code_Highlighter,
	renderers:           []Code_Renderer, // the first one for a language wins
	allowed_elements:    Maybe([]string),
	disallowed_elements: Maybe([]string),
	unwrap_disallowed:   bool, // keep the children of filtered elements
	url_hook:            Url_Hook,
	id_prefix:           string,
}

// Render Markdown to formatted HTML. `html` is borrowed until the next use of `c`.
render_formatted_html :: proc(
	c: ^Context,
	input: string,
	options: ^Html_Options,
) -> (
	html: string,
	err: Error,
) {
	if options.allowed_elements != nil && options.disallowed_elements != nil do return "", .Conflicting_Filters
	prefix := escape_html(options.id_prefix, context.temp_allocator)
	config := config_from_options(options.options)
	config.skip_html = true
	config.html = options
	config.id_prefix = prefix
	config.format = {.On}
	if !options.no_line_numbers do config.format += {.Numbers}
	if !options.no_copy_button do config.format += {.Copy}
	if !options.no_download_button do config.format += {.Download}
	if options.active do config.format += {.Active}
	defer c.config.html = nil
	c.partial_line = options.incomplete && len(input) > 0 && input[len(input) - 1] != '\n' && input[len(input) - 1] != '\r'
	context_render(c, input, config) or_return
	if is_filtered(options) do filter_elements(c, options)
	for hook in options.hooks {
		if hook.render == nil do continue
		if hook.tag == "inlineCode" {
			map_code(c, hook, true)
			continue
		}
		if !is_hook_tag(hook.tag) do continue
		split := false
		if hook.tag == "code" do for other in options.hooks do split |= other.tag == "inlineCode" && other.render != nil
		if split {
			map_code(c, hook, false)
		} else {
			mapped := make([dynamic]u8, 0, len(c.out), context.temp_allocator)
			map_elements(&mapped, string(c.out[:]), hook)
			clear(&c.out)
			append(&c.out, ..mapped[:])
		}
	}
	return string(c.out[:]), .None
}

@(private)
is_filtered :: proc(o: ^Html_Options) -> bool {
	return o != nil && (o.allowed_elements != nil || o.disallowed_elements != nil)
}

@(private)
excludes :: proc(o: ^Html_Options, tag: string) -> bool {
	if o == nil do return false
	if allowed, ok := o.allowed_elements.?; ok do return !contains_name(allowed, tag)
	if disallowed, ok := o.disallowed_elements.?; ok do return contains_name(disallowed, tag)
	return false
}

@(private)
has_plugins :: proc(o: ^Html_Options) -> bool {
	return o != nil && len(o.renderers) != 0
}

@(private)
has_url_hook :: proc(c: ^Context) -> bool {
	return c.config.html != nil && c.config.html.url_hook.transform != nil
}

// Run the URL hook on the escaped URL at `at`, the end of the output, and write the result in
// its place. A footnote link gets the id prefix afterwards. False when the URL must go.
@(private)
hook_url :: proc(c: ^Context, at: int, kind: Url_Kind, footnote: bool) -> bool {
	hook := c.config.html.url_hook
	url := decode_html(string(c.out[at:]), context.temp_allocator)
	result, ok := hook.transform(hook.data, url, kind, context.temp_allocator)
	if !ok || !default_url_allowed(result) do return false
	resize(&c.out, at)
	if footnote && strings.has_prefix(result, "#") {
		out_byte(c, '#')
		out_id_prefix(c)
		result = result[1:]
	}
	escape_html_append(&c.out, result)
	return true
}

@(private = "file")
code_options :: proc(c: ^Context, r: u32, live: bool) -> Code_Options {
	rec := c.recs[r]
	code, language, meta: [dynamic]u8
	code.allocator = context.temp_allocator
	language.allocator = context.temp_allocator
	meta.allocator = context.temp_allocator
	code_lines(c, &code, r, false)
	info_word(c, &language, rec, false)
	info_meta(c, &meta, rec, false)
	return {string(code[:]), len(language) == 0 ? "text" : string(language[:]), string(meta[:]), live}
}

// Let a renderer replace the code block that starts at `start`, whose header is written. Its
// attributes start at `attributes`. False when the block stays.
@(private)
html_custom_block :: proc(c: ^Context, r: u32, start, attributes: int, live: bool) -> bool {
	options := code_options(c, r, live)
	renderer: ^Code_Renderer
	for &candidate in c.config.html.renderers {
		if contains_name(candidate.languages, options.language) {
			renderer = &candidate
			break
		}
	}
	if renderer == nil do return false
	// Open code ends with an added LF. Drop it from a partial line.
	if live && c.partial_line do options.code = strings.trim_suffix(options.code, "\n")
	html := renderer.render(renderer.data, options, context.temp_allocator) or_return
	if html != "" && renderer.frame {
		// The buttons of a closed block take the source from `data-code`.
		if !live {
			header := strings.clone(string(c.out[attributes:]), context.temp_allocator)
			resize(&c.out, attributes)
			out_str(c, " data-code=\"")
			code_lines(c, &c.out, r, true)
			out_byte(c, '"')
			out_str(c, header)
		}
		out_str(c, html)
		out_str(c, "</div>")
	} else {
		resize(&c.out, start)
		out_str(c, html)
	}
	append(&c.opaque, [2]int{start, len(c.out)})
	out_byte(c, '\n')
	return true
}

// Write the code of a block through the highlighter. False without one or for plain text.
@(private)
html_highlighted_code :: proc(c: ^Context, r: u32, live: bool) -> bool {
	if c.config.html == nil || c.config.html.highlighter.highlight == nil do return false
	h := c.config.html.highlighter
	html := h.highlight(h.data, code_options(c, r, live), context.temp_allocator) or_return
	append_line_groups(&c.out, html)
	return true
}

// Wrap highlighted code in groups of 64 lines. Each LF stays inside its group, and an LF inside
// an element never splits one.
@(private)
append_line_groups :: proc(dst: ^[dynamic]u8, body: string) {
	start, lines, depth := 0, 0, 0
	for i := 0; i < len(body); i += 1 {
		switch body[i] {
		case '<':
			if i + 1 < len(body) && body[i + 1] == '/' {
				depth -= 1
			} else if end := strings.index_byte(body[i:], '>'); end < 1 || body[i + end - 1] != '/' {
				depth += 1
			}
		case '\n':
			lines += 1
			if lines >= 64 && depth == 0 {
				append(dst, LINE_GROUP)
				append(dst, body[start:i + 1])
				append(dst, "</span>")
				start = i + 1
				lines = 0
			}
		}
	}
	if start == 0 || start < len(body) {
		append(dst, LINE_GROUP)
		append(dst, body[start:])
		append(dst, "</span>")
	}
}

// Whether a formatted tag has no closing tag: an HTML void tag or a self-closing one. Every
// formatted tag has an attribute after its name.
@(private = "file")
is_void_tag :: proc(tag: string) -> bool {
	return(
		strings.has_suffix(tag, "/>") ||
		strings.has_prefix(tag, "<br ") ||
		strings.has_prefix(tag, "<hr ") ||
		strings.has_prefix(tag, "<img ") ||
		strings.has_prefix(tag, "<input ") \
	)
}

@(private = "file")
is_void_name :: proc(name: string) -> bool {
	return name == "br" || name == "hr" || name == "img" || name == "input"
}

// Apply the element filters to the output outside code blocks.
@(private = "file")
filter_elements :: proc(c: ^Context, options: ^Html_Options) {
	source := strings.clone(string(c.out[:]), context.temp_allocator)
	clear(&c.out)
	// Tags open inside an excluded element, which is dropped whole. An element can hold code
	// blocks, so the count lasts for the whole output.
	dropped := 0
	cursor := 0
	for i in 0 ..= len(c.opaque) {
		block := i < len(c.opaque) ? c.opaque[i] : [2]int{len(source), len(source)}
		// The writer escapes `<` in text, so each `<` starts a tag.
		html := source[cursor:block[0]]
		cursor = block[1]
		from := 0
		for at := strings.index_byte(html, '<'); at >= 0; {
			end := at + strings.index_byte(html[at:], '>') + 1
			tag := html[at:end]
			next := strings.index_byte(html[end:], '<')
			following := next < 0 ? -1 : end + next
			defer at = following
			closing := tag[1] == '/'
			if dropped > 0 {
				if !closing {
					if !is_void_tag(tag) do dropped += 1
				} else {
					dropped -= 1
					if dropped == 0 do from = end
				}
				continue
			}
			name := tag[closing ? 2 : 1:]
			name = name[:strings.index_any(name, " >")]
			if !excludes(options, name) || (closing && !options.unwrap_disallowed) do continue
			append(&c.out, html[from:at])
			from = end
			if !options.unwrap_disallowed && !is_void_name(name) && !strings.has_suffix(tag, "/>") do dropped = 1
		}
		if dropped == 0 {
			append(&c.out, html[from:])
			append(&c.out, source[block[0]:block[1]])
		}
	}
}

// A lowercase letter, then lowercase letters, digits, or `-`.
@(private = "file")
is_hook_tag :: proc(tag: string) -> bool {
	for ch, i in transmute([]u8)tag {
		if ch - 'a' < 26 do continue
		if i == 0 || !(is_digit(ch) || ch == '-') do return false
	}
	return tag != ""
}

// Run a hook on each of its elements in `html`, inner elements first.
@(private = "file")
map_elements :: proc(dst: ^[dynamic]u8, html: string, hook: Element_Hook) {
	void := is_void_name(hook.tag)
	// The output start of each open element.
	open := make([dynamic]int, context.temp_allocator)
	cursor := 0
	for at := 0; at < len(html); {
		next := strings.index_byte(html[at:], '<')
		if next < 0 do break
		at += next
		closing := at + 1 < len(html) && html[at + 1] == '/'
		name := at + (closing ? 2 : 1)
		after := name + len(hook.tag)
		// Kept raw tags such as `<a-card>` may start with the name.
		if after >= len(html) ||
		   html[name:after] != hook.tag ||
		   (html[after] != ' ' && html[after] != '/' && html[after] != '>') {
			at += 1
			continue
		}
		size := strings.index_byte(html[after:], '>')
		if size < 0 do break
		end := after + size + 1
		append(dst, html[cursor:at])
		self_closing := void || html[end - 2] == '/'
		start := len(dst)
		append(dst, html[at:end])
		cursor = end
		at = end
		if !closing && !self_closing {
			append(&open, start)
			continue
		}
		if closing {
			if self_closing || len(open) == 0 do continue
			start = pop(&open)
		}
		element := strings.clone(string(dst[start:]), context.temp_allocator)
		resize(dst, start)
		append(dst, hook.render(hook.data, element, context.temp_allocator))
	}
	append(dst, html[cursor:])
}

// Run a hook on the code elements outside `<pre>`, or on those inside it. The leftmost `<pre`
// or `<code` starts an element when its first closing tag follows.
@(private = "file")
map_code :: proc(c: ^Context, hook: Element_Hook, inline: bool) {
	find :: proc(html: string, from: int, tag: string) -> int {
		at := strings.index(html[from:], tag)
		return at < 0 ? -1 : from + at
	}
	html := strings.clone(string(c.out[:]), context.temp_allocator)
	clear(&c.out)
	from := 0
	pre := find(html, 0, "<pre")
	code := inline ? find(html, 0, "<code") : -1
	for inline ? code >= 0 : pre >= 0 {
		is_pre := pre >= 0 && (!inline || pre < code)
		at := is_pre ? pre : code
		name := at + (is_pre ? 4 : 5)
		open := -1
		if name >= len(html) || !is_name_byte(html[name]) do open = find(html, name, ">")
		close := open < 0 ? -1 : find(html, open + 1, is_pre ? "</pre>" : "</code>")
		next := close < 0 ? name : close + (is_pre ? 6 : 7)
		if close >= 0 && is_pre != inline {
			append(&c.out, html[from:at])
			if inline {
				append(&c.out, hook.render(hook.data, html[at:next], context.temp_allocator))
			} else {
				map_elements(&c.out, html[at:next], hook)
			}
			from = next
		}
		if pre >= 0 && pre < next do pre = find(html, next, "<pre")
		if inline && code < next do code = find(html, next, "<code")
	}
	append(&c.out, html[from:])
}

// The name of the file that a code block downloads as. Only letters and digits make an
// extension. The caller owns the result.
code_download_name :: proc(language: string, allocator := context.allocator) -> string {
	extension := language
	for ch in transmute([]u8)language do if !is_alnum(ch) do extension = ""
	return strings.concatenate({"code.", extension == "" ? "txt" : extension}, allocator)
}

// Ported from vscode/src/vs/base/browser/markdownRenderer.ts, common/htmlContent.ts and
// common/iconLabels.ts (MIT)
package words

import "core:strconv"
import "core:strings"
import "hc:base"

// Markdown of the editor, its language servers and its extensions: hovers, completion details,
// messages. This turns a `base.Markdown_String` into the tree of tree.odin with the extras and
// the security rules of Monaco's renderer.

// Longer values would freeze the UI, so they end with `…`. In UTF-16 units.
MARKDOWN_STRING_LIMIT :: 100_000

Image_Filter :: struct {
	data:    rawptr,
	// Whether a remote image may load. Local files and `data:` URLs do not need it.
	allowed: proc(data: rawptr, uri: base.Uri) -> bool,
	// Schemes that always ask, also when they would count as local.
	schemes: []string,
}

// The raw HTML that a Markdown_String can hold. Create it once; it is read-only afterwards, so
// threads can share it.
Editor_Html :: struct {
	markup: Allowed_Html, // with `support_html`
	span:   Allowed_Html, // of trusted strings without `support_html`: only styled spans
}

@(private = "file", rodata)
MARKUP_TAGS := [?]string {
	"a", "abbr", "b", "bdo", "blockquote", "br", "caption", "cite", "code", "col", "colgroup", "dd",
	"del", "details", "dfn", "div", "dl", "dt", "em", "figcaption", "figure", "h1", "h2", "h3", "h4",
	"h5", "h6", "hr", "i", "img", "input", "ins", "kbd", "label", "li", "mark", "ol", "p", "pre", "q",
	"rp", "rt", "ruby", "s", "samp", "small", "source", "span", "strike", "strong", "sub", "summary",
	"sup", "table", "tbody", "td", "tfoot", "th", "thead", "time", "tr", "tt", "u", "ul", "var",
	"video", "wbr",
}

@(private = "file", rodata)
MARKUP_ATTRIBUTES := [?]string {
	"align", "autoplay", "alt", "colspan", "controls", "draggable", "height", "href", "loop", "muted",
	"playsinline", "poster", "rowspan", "src", "target", "title", "type", "width", "start", "checked",
	"disabled", "value",
}

@(private = "file", rodata)
SPAN_ATTRIBUTES := [?]string {
	"align", "autoplay", "alt", "colspan", "controls", "draggable", "height", "href", "loop", "muted",
	"playsinline", "poster", "rowspan", "src", "target", "title", "type", "width", "start", "checked",
	"disabled", "value", "style", "class",
}

editor_html_create :: proc(allocator := context.allocator) -> (html: Editor_Html) {
	tags: [len(MARKUP_TAGS)]Allowed_Tag
	span := Allowed_Tag{"span", SPAN_ATTRIBUTES[:]}
	for name, i in MARKUP_TAGS do tags[i] = name == "span" ? span : {name, MARKUP_ATTRIBUTES[:]}
	err: Error
	html.markup, err = allowed_html_create(tags[:], allocator)
	assert(err == .None)
	html.span, err = allowed_html_create({span}, allocator)
	assert(err == .None)
	for list in ([?]Allowed_Html{html.markup, html.span}) {
		for e in list.elements {
			if e.name != "span" do continue
			for &a in e.attributes {
				if a.name == "style" do a.check = is_span_style
				if a.name == "class" do a.check = is_codicon_class
			}
		}
	}
	return
}

editor_html_destroy :: proc(html: ^Editor_Html, allocator := context.allocator) {
	allowed_html_destroy(&html.markup, allocator)
	allowed_html_destroy(&html.span, allocator)
}

// The declarations a span may set, in this order and without spaces: `color`,
// `background-color` (each a hex color or a `--vscode-*` variable), `display:inline-block` and
// `border-radius` in pixels. Each ends with `;`.
@(private = "file")
is_span_style :: proc(value: string) -> bool {
	color :: proc(style: string, property: string) -> string {
		if !strings.has_prefix(style, property) do return style
		at := len(property)
		if at < len(style) && style[at] == '#' {
			start := at + 1
			at = start
			for at < len(style) && is_hex(style[at]) do at += 1
			if at == start do return style
		} else if strings.has_prefix(style[at:], "var(--vscode-") {
			at += len("var(--vscode")
			for at < len(style) && style[at] == '-' {
				start := at + 1
				at = start
				for at < len(style) && is_alnum(style[at]) do at += 1
				if at == start do return style
			}
			if at >= len(style) || style[at] != ')' do return style
			at += 1
		} else do return style
		if at >= len(style) || style[at] != ';' do return style
		return style[at + 1:]
	}
	is_hex :: proc(ch: u8) -> bool {
		return is_digit(ch) || (ch | 32) - 'a' < 6
	}
	rest := color(value, "color:")
	rest = color(rest, "background-color:")
	rest = strings.trim_prefix(rest, "display:inline-block;")
	if strings.has_prefix(rest, "border-radius:") {
		at := len("border-radius:")
		start := at
		for at < len(rest) && is_digit(rest[at]) do at += 1
		if at == start || !strings.has_prefix(rest[at:], "px;") do return false
		rest = rest[at + 3:]
	}
	return rest == ""
}

// `codicon codicon-name`, and maybe ` codicon-modifier-name`.
@(private = "file")
is_codicon_class :: proc(value: string) -> bool {
	name :: proc(s: string) -> int {
		at := 0
		for at < len(s) && (s[at] - 'a' < 26 || s[at] == '-') do at += 1
		return at
	}
	PREFIX :: "codicon codicon-"
	MODIFIER :: " codicon-modifier-"
	if !strings.has_prefix(value, PREFIX) do return false
	rest := value[len(PREFIX):]
	size := name(rest)
	if size == 0 do return false
	rest = rest[size:]
	if rest == "" do return true
	if !strings.has_prefix(rest, MODIFIER) do return false
	rest = rest[len(MODIFIER):]
	return rest != "" && name(rest) == len(rest)
}

Markdown_String_Config :: struct {
	html:                ^Editor_Html, // nil drops all raw HTML
	html_as_text:        bool, // show HTML that is not kept as text
	incomplete:          bool, // complete unfinished syntax of a growing value
	breaks:              bool,
	math:                bool,
	extra_link_schemes:  []string, // lowercase
	extra_image_schemes: []string,
	remote_images:       Image_Filter, // without `allowed`, all remote images may load
	transform_uri:       Url_Hook,
}

@(private = "file", rodata)
LINK_SCHEMES := [?]string {
	base.SCHEMAS_HTTP,
	base.SCHEMAS_HTTPS,
	base.SCHEMAS_MAILTO,
	base.SCHEMAS_FILE,
	base.SCHEMAS_VSCODE_FILE_RESOURCE,
	base.SCHEMAS_VSCODE_REMOTE,
	base.SCHEMAS_VSCODE_REMOTE_RESOURCE,
	base.SCHEMAS_VSCODE_NOTEBOOK_CELL,
	base.SCHEMAS_INTERNAL, // for links that the action handler opens
}

@(private = "file", rodata)
IMAGE_SCHEMES := [?]string {
	base.SCHEMAS_HTTP,
	base.SCHEMAS_HTTPS,
	base.SCHEMAS_DATA,
	base.SCHEMAS_FILE,
	base.SCHEMAS_VSCODE_FILE_RESOURCE,
	base.SCHEMAS_VSCODE_REMOTE,
	base.SCHEMAS_VSCODE_REMOTE_RESOURCE,
}

// The tree options of a Markdown_String. They borrow from `m` and `config`, and use
// `allocator` only to join scheme lists.
markdown_string_options :: proc(
	m: base.Markdown_String,
	config := Markdown_String_Config{},
	allocator := context.temp_allocator,
) -> (
	o: Tree_Options,
) {
	o.incomplete = config.incomplete
	o.math = config.math
	o.breaks = config.breaks
	o.icons = m.support_theme_icons
	o.alerts = m.support_alert_syntax
	o.image_sizes = true
	o.editor_rules = true
	o.trust = m.is_trusted
	o.base_uri = m.base_uri
	o.uris = m.uris
	o.url_hook = config.transform_uri
	o.image_filter = config.remote_images
	if len(o.image_filter.schemes) == 0 do o.image_filter.schemes = config.extra_image_schemes
	o.link_schemes = LINK_SCHEMES[:]
	o.image_schemes = IMAGE_SCHEMES[:]
	if len(config.extra_link_schemes) != 0 {
		o.link_schemes = join_names(LINK_SCHEMES[:], config.extra_link_schemes, allocator)
	}
	if len(config.extra_image_schemes) != 0 {
		o.image_schemes = join_names(IMAGE_SCHEMES[:], config.extra_image_schemes, allocator)
	}
	if !m.support_html && config.html_as_text {
		o.escape_html = true
	} else if config.html != nil {
		o.tags_as_text = config.html_as_text
		if m.support_html {
			o.allowed = &config.html.markup
		} else if is_trusted(m.is_trusted) {
			o.allowed = &config.html.span
		}
	}
	return
}

// Parse a Markdown_String into `t`, which must be initialized.
markdown_string_parse :: proc(
	c: ^Context,
	t: ^Tree,
	m: base.Markdown_String,
	config := Markdown_String_Config{},
) -> Error {
	options := markdown_string_options(m, config)
	return tree_parse(c, t, truncate_markdown(m.value, context.temp_allocator), &options)
}

// The value up to MARKDOWN_STRING_LIMIT: `value` itself, or a cut copy that ends with `…`.
truncate_markdown :: proc(value: string, allocator := context.allocator) -> string {
	if len(value) <= MARKDOWN_STRING_LIMIT do return value
	units := 0
	for r, at in value {
		units += r > 0xffff ? 2 : 1
		if units > MARKDOWN_STRING_LIMIT do return strings.concatenate({value[:at], "…"}, allocator)
	}
	return value
}

// Trust.

@(private = "file")
is_trusted :: proc(trust: base.Markdown_Trust) -> bool {
	switch v in trust {
	case bool:
		return v
	case base.Markdown_String_Trusted_Options:
		return true
	}
	return false
}

// The command id of a `command:` link, still percent-encoded and without its arguments.
@(private)
command_of :: proc(url: string) -> (command: string, ok: bool) {
	if !has_fold_prefix(url, "command:") do return "", false
	command = url[len("command:"):]
	if end := strings.index_any(command, "?#"); end >= 0 do command = command[:end]
	return command, true
}

@(private)
command_trusted :: proc(trust: base.Markdown_Trust, command: string) -> bool {
	options, limited := trust.(base.Markdown_String_Trusted_Options)
	if !limited do return is_trusted(trust)
	url := strings.concatenate({"command:", command}, context.temp_allocator)
	uri, ok := base.uri_parse(url, allocator = context.temp_allocator)
	return ok && contains_name(options.enabled_commands, uri.path)
}

// Whether `s` starts with `prefix`, which is lowercase, in any case.
@(private)
has_fold_prefix :: proc(s, prefix: string) -> bool {
	return len(s) >= len(prefix) && strings.equal_fold(s[:len(prefix)], prefix)
}

// URLs.

// A word character, then word characters, `+`, `.` or `-`, then `:`.
@(private)
has_url_scheme :: proc(url: string) -> bool {
	for ch, i in transmute([]u8)url {
		if is_name_byte(ch) do continue
		if i > 0 && ch == ':' do return true
		if i == 0 || !(ch == '+' || ch == '.' || ch == '-') do return false
	}
	return false
}

// Resolves a link or image destination against the base URI of its Markdown. A destination
// with a scheme stays unchanged. The caller owns the result.
resolve_with_base_uri :: proc(base_uri: base.Uri, href: string, allocator := context.allocator) -> string {
	if has_url_scheme(href) do return strings.clone(href, allocator)
	directory := base_uri
	if !strings.has_suffix(base_uri.path, "/") {
		directory = base.resources_dirname(base_uri, context.temp_allocator)
	}
	resolved := base.resources_resolve_path(directory, href, context.temp_allocator)
	return base.uri_to_string(resolved, allocator = allocator)
}

// Split `path|width=100,height=50`. A size that is missing or too large is 0. `path` borrows.
parse_href_and_dimensions :: proc(href: string) -> (path: string, width, height: u32) {
	size :: proc(parameters, name: string) -> u32 {
		rest := parameters
		for {
			at := strings.index(rest, name)
			if at < 0 do return 0
			rest = rest[at + len(name):]
			end := 0
			for end < len(rest) && is_digit(rest[end]) do end += 1
			if end == 0 do continue
			value, ok := strconv.parse_uint(rest[:end], 10)
			return ok && end < 10 ? u32(value) : 0
		}
	}
	bar := strings.index_byte(href, '|')
	if bar < 0 do return strings.trim_space(href), 0, 0
	parameters := href[bar + 1:]
	if end := strings.index_byte(parameters, '|'); end >= 0 do parameters = parameters[:end]
	return strings.trim_space(href[:bar]), size(parameters, "width="), size(parameters, "height=")
}

@(private = "file")
is_local_file :: proc(uri: base.Uri) -> bool {
	if uri.scheme != base.SCHEMAS_FILE || uri.authority != "" do return false
	// A UNC path in the path itself, such as `file:////server/share`.
	return !(len(uri.path) > 1 && is_slash(uri.path[0]) && is_slash(uri.path[1]))
}

@(private = "file")
is_slash :: proc(ch: u8) -> bool {
	return ch == '/' || ch == '\\'
}

// Whether an image passes the filter. Both its URL and the one that `uris` maps it to must.
@(private)
image_allowed :: proc(source: string, o: ^Tree_Options) -> bool {
	allowed :: proc(uri: base.Uri, filter: Image_Filter) -> bool {
		return is_local_file(uri) || uri.scheme == base.SCHEMAS_DATA || filter.allowed(filter.data, uri)
	}
	href := source
	if base_uri, ok := o.base_uri.?; ok {
		if !has_url_scheme(source) && base_uri.scheme == base.SCHEMAS_FILE && !is_local_file(base_uri) do return false
		href = resolve_with_base_uri(base_uri, source, context.temp_allocator)
	}
	uri, ok := base.uri_parse(href, allocator = context.temp_allocator)
	if !ok do return false
	mapped: base.Uri
	has_mapped := false
	if !strings.has_prefix(href, "data:") do mapped, has_mapped = o.uris[href]
	if contains_name(o.image_filter.schemes, uri.scheme) {
		return o.image_filter.allowed(o.image_filter.data, has_mapped ? mapped : uri)
	}
	if !allowed(uri, o.image_filter) do return false
	if !has_mapped do return true
	// A remote extension host maps local files to the same file on its remote authority.
	remote_file :=
		is_local_file(uri) &&
		mapped.scheme == base.SCHEMAS_VSCODE_REMOTE &&
		mapped.path == uri.path &&
		mapped.query == uri.query &&
		mapped.fragment == uri.fragment
	return remote_file || allowed(mapped, o.image_filter)
}

// The tooltip of a link: its title; the path of a file link; nothing for a command, whose URL
// means nothing to a reader; else its URL. The caller owns the result.
link_tooltip :: proc(n: ^Node, allocator := context.allocator) -> string {
	if n.title != "" do return strings.clone(n.title, allocator)
	if .Command in n.flags || .Blocked in n.flags do return ""
	if strings.has_prefix(n.url, "file:") {
		if uri, ok := base.uri_parse(n.url, allocator = context.temp_allocator); ok {
			path := base.uri_fs_path(uri, context.temp_allocator)
			if uri.fragment == "" do return strings.clone(path, allocator)
			return strings.concatenate({path, "#", uri.fragment}, allocator)
		}
	}
	return strings.clone(n.url, allocator)
}

// The language id in the first word of an info string, as in `ts{1,3}` or `ts:file.ts`. Borrows.
code_block_language_id :: proc(language: string) -> string {
	for ch, i in transmute([]u8)language {
		if is_white_byte(ch) || strings.index_byte("+|:,{?", ch) >= 0 do return language[:i]
	}
	return language
}

// Icons.

// The icon at the start of `text`: `$(name)` or `$(name~modifier)`. `size` is 0 for none.
@(private)
icon_at :: proc(text: string) -> (name, modifier: string, size: int) {
	if !strings.has_prefix(text, "$(") do return
	at := 2
	for at < len(text) && (is_alnum(text[at]) || text[at] == '-') do at += 1
	name = text[2:at]
	if name == "" do return
	if at < len(text) && text[at] == '~' {
		at += 1
		start := at
		for at < len(text) && is_alpha(text[at]) do at += 1
		modifier = text[start:at]
		if modifier == "" do return
	}
	if at >= len(text) || text[at] != ')' do return
	return name, modifier, at + 1
}

// Alerts.

// The heading of an alert; its icon is a codicon.
Alert_Info :: struct {
	title, severity, icon: string,
}

@(rodata)
ALERTS := [Alert]Alert_Info {
	.None      = {},
	.Note      = {"Note", "note", "info"},
	.Tip       = {"Tip", "tip", "light-bulb"},
	.Important = {"Important", "important", "comment"},
	.Warning   = {"Warning", "warning", "alert"},
	.Caution   = {"Caution", "caution", "stop"},
}

// Turn quotes that start with `[!NOTE]` and the like into alerts, and remove the marker.
@(private)
mark_alerts :: proc(t: ^Tree, escaped: []Node_Id) {
	search: for id in 1 ..< Node_Id(len(t.nodes)) {
		if t.nodes[id].kind != .Quote do continue
		paragraph := t.nodes[id].first
		if paragraph == 0 || t.nodes[paragraph].kind != .Paragraph do continue
		for other in escaped do if other == paragraph do continue search
		text := t.nodes[paragraph].first
		if text == 0 || t.nodes[text].kind != .Text do continue
		value := strings.trim_left_space(t.nodes[text].text)
		if !strings.has_prefix(value, "[!") do continue
		end := strings.index_byte(value, ']')
		if end < 0 do continue
		alert := Alert.None
		for info, kind in ALERTS {
			if kind != .None && strings.equal_fold(value[2:end], info.severity) do alert = kind
		}
		if alert == .None do continue
		t.nodes[id].alert = alert
		rest := strings.clone(value[end + 1:], t.allocator)
		string_drop(t.nodes[text].text, t.allocator)
		t.nodes[text].text = rest
		if rest != "" do continue
		string_drop(rest, t.allocator)
		t.nodes[text].text = ""
		after := t.nodes[text].next
		tree_remove(t, text)
		if after != 0 && t.nodes[after].kind == .Soft_Break do tree_remove(t, after)
	}
}

// Plain text.

Plaintext_Options :: struct {
	// Keep the fences of code blocks.
	include_code_fences: bool,
	// Show links without text by the last part of their path.
	use_link_formatter:  bool,
	// The text of a code block that shows as something else than its source; false keeps the
	// code. The strings are borrowed; allocate the result with `allocator`.
	code_block_text:     proc(
		data: rawptr,
		language, code: string,
		allocator := context.allocator,
	) -> (
		text: string,
		ok: bool,
	),
	data:                rawptr,
}

// The text of Markdown without its syntax, such as `Header` for `# Header`. Raw HTML and images
// go away. The caller owns the result.
render_as_plaintext :: proc(
	c: ^Context,
	markdown: string,
	options := Plaintext_Options{},
	allocator := context.allocator,
) -> (
	text: string,
	err: Error,
) {
	t: Tree
	tree_init(&t)
	defer tree_destroy(&t)
	tree_options: Tree_Options
	tree_parse(c, &t, truncate_markdown(markdown, context.temp_allocator), &tree_options) or_return
	return tree_plaintext(&t, t.root, options, allocator), .None
}

// The same for the subtree of a parsed node.
tree_plaintext :: proc(
	t: ^Tree,
	id: Node_Id,
	options := Plaintext_Options{},
	allocator := context.allocator,
) -> string {
	out := make([dynamic]u8, context.temp_allocator)
	plain_block(&out, t, id, options)
	return strings.clone(strings.trim_space(string(out[:])), allocator)
}

@(private = "file")
plain_block :: proc(out: ^[dynamic]u8, t: ^Tree, id: Node_Id, options: Plaintext_Options) {
	n := t.nodes[id]
	#partial switch n.kind {
	case .Rule:
	case .Paragraph, .Heading:
		plain_inlines(out, t, id, options)
		append(out, '\n')
	case .Table_Cell:
		plain_inlines(out, t, id, options)
	case .Code_Block, .Math_Block:
		code := strings.trim_suffix(n.text, "\n")
		if options.code_block_text != nil {
			text, ok := options.code_block_text(
				options.data,
				code_block_language_id(n.language),
				code,
				context.temp_allocator,
			)
			if ok {
				append(out, "\n")
				append(out, text)
				append(out, "\n")
				return
			}
		}
		if options.include_code_fences do append(out, "\n```\n")
		append(out, code)
		if options.include_code_fences do append(out, "\n```\n")
	case .Document, .Quote, .List_Item, .Footnote, .Element, .Ordered_List, .Bullet_List, .Footnotes, .Table, .Table_Row:
		separator := ""
		#partial switch n.kind {
		case .Ordered_List, .Bullet_List, .Footnotes, .Table:
			separator = "\n"
		case .Table_Row:
			separator = " "
		}
		for child := n.first; child != 0; child = t.nodes[child].next {
			if child != n.first do append(out, separator)
			plain_block(out, t, child, options)
		}
		if separator == "\n" do append(out, "\n")
	case:
		plain_inlines(out, t, id, options)
	}
}

@(private = "file")
plain_inlines :: proc(out: ^[dynamic]u8, t: ^Tree, id: Node_Id, options: Plaintext_Options) {
	for at := id; at != 0; {
		n := &t.nodes[at]
		skip := false
		#partial switch n.kind {
		case .Text, .Code_Span, .Math, .Island:
			append(out, n.text)
		case .Soft_Break, .Hard_Break:
			append(out, '\n')
		case .Icon:
			append(out, "$(")
			append(out, n.name)
			if n.meta != "" {
				append(out, '~')
				append(out, n.meta)
			}
			append(out, ')')
		case .Footnote_Ref:
			append(out, '[')
			append_number(out, n.number)
			append(out, ']')
		case .Link:
			if !options.use_link_formatter do break
			skip = true
			text := strings.trim_space(tree_inline_text(t, at, context.temp_allocator))
			if text == "" {
				if uri, ok := base.uri_parse(n.destination, allocator = context.temp_allocator); ok {
					text = base.resources_basename(uri)
				}
			}
			append(out, text)
		}
		at = skip ? tree_skip(t, at, id) : tree_next(t, at, id)
	}
}

@(private = "file")
join_names :: proc(a, b: []string, allocator := context.allocator) -> []string {
	names := make([]string, len(a) + len(b), allocator)
	copy(names, a)
	copy(names[len(a):], b)
	return names
}

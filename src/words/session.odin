// Ported from pierre/packages/words/lib/core.ts (Apache-2.0)
package words

import "core:slice"
import "core:strings"

// Incremental rendering of a growing input. A session keeps completed output and parses only
// the unfinished end again.

// What the HTML session and the document session share: the input so far, and how much of it
// is completed.
@(private)
Stream :: struct {
	previous:    [dynamic]u8,
	mode:        [dynamic]u8, // the options of the last parse
	offset:      int, // the input before it is completed
	definitions: bool, // a definition can change any block, so nothing is completed
	started:     bool,
}

@(private)
stream_init :: proc(s: ^Stream, allocator := context.allocator) {
	s^ = {}
	s.previous.allocator = allocator
	s.mode.allocator = allocator
}

@(private)
stream_destroy :: proc(s: ^Stream) {
	delete(s.previous)
	delete(s.mode)
	s^ = {}
}

@(private)
append_mode_string :: proc(dst: ^[dynamic]u8, s: string) {
	size := transmute([4]u8)u32(len(s))
	append(dst, ..size[:])
	append(dst, s)
}

// Write what the output depends on besides the input.
@(private)
append_mode :: proc(dst: ^[dynamic]u8, config: Config) {
	append(
		dst,
		u8(config.frontmatter),
		u8(config.incomplete),
		u8(config.cjk),
		u8(config.math),
		u8(config.math_as_code),
		u8(config.escape_html),
		u8(config.allowed != nil),
		transmute(u8)config.format,
	)
	append_mode_string(dst, config.id_prefix)
	for name in config.inline_islands do append_mode_string(dst, name)
	if config.allowed == nil do return
	for e in config.allowed.elements {
		append(dst, 0xff)
		append_mode_string(dst, e.name)
		for a in e.attributes do append_mode_string(dst, a.name)
	}
}

// Parse what `input` adds. `reset` says that the completed output is no longer valid;
// `unchanged` that nothing changed since the last call, and nothing was parsed. Call
// stream_finish after a successful parse. `extra_mode` holds options that `options` does not.
@(private)
stream_parse :: proc(
	s: ^Stream,
	c: ^Context,
	input: string,
	options: Config,
	extra_mode := "",
) -> (
	reset, unchanged: bool,
	err: Error,
) {
	mode := make([dynamic]u8, context.temp_allocator)
	append_mode(&mode, options)
	append(&mode, extra_mode)
	same_mode := s.started && slice.equal(mode[:], s.mode[:])
	extends := strings.has_prefix(input, string(s.previous[:]))
	if same_mode && extends && len(input) == len(s.previous) do return false, true, .None
	reset = !same_mode || !extends || s.definitions
	// A byte order mark after completed input is content, but the parser would drop it.
	if s.offset != 0 && strings.has_prefix(input[min(s.offset, len(input)):], "\uFEFF") do reset = true
	config := options
	from := reset ? 0 : s.offset
	config.frontmatter = options.frontmatter && from == 0
	context_parse(c, input[from:], config) or_return
	if from != 0 && has_definitions(c) {
		reset = true
		from = 0
		config.frontmatter = options.frontmatter
		context_parse(c, input, config) or_return
	}
	if reset do s.offset = 0
	if !s.started || !same_mode {
		clear(&s.mode)
		append(&s.mode, ..mode[:])
	}
	if extends && s.started {
		append(&s.previous, input[len(s.previous):])
	} else {
		clear(&s.previous)
		append(&s.previous, input)
	}
	s.definitions = has_definitions(c)
	s.started = true
	return
}

// The length of the parsed input that is now completed, 0 for none, once the output is built.
@(private)
stream_finish :: proc(s: ^Stream, c: ^Context, boundary: u32) -> bool {
	if s.definitions || boundary == 0 do return false
	size := len(s.previous) - s.offset
	if int(boundary) > size do return false
	// A `---` line that opens the input can still become frontmatter.
	if c.config.frontmatter && !c.has_meta && s.offset == 0 && opens_frontmatter(string(s.previous[:])) do return false
	s.offset += int(boundary)
	return true
}

@(private = "file")
opens_frontmatter :: proc(input: string) -> bool {
	text := strings.trim_prefix(input, "\uFEFF")
	if !strings.has_prefix(text, "---") do return false
	line := text[3:]
	if end := strings.index_any(line, "\r\n"); end >= 0 do line = line[:end]
	return strings.trim_right(line, " \t") == ""
}

// The result of one session render. The strings are borrowed until the next render.
Html_Update :: struct {
	stable:   string, // HTML of completed blocks
	addition: string, // HTML completed since the previous revision
	pending:  string, // HTML that can still change
	reset:    bool, // the previous `stable` is no longer valid
	// After a skipped revision, use `stable` instead of `addition`.
	revision: u64,
}

// Renders a growing string to HTML. It omits raw HTML, except what `allowed` keeps, and renders
// an open code fence as `<pre data-markdown-incomplete>`.
Html_Session :: struct {
	stream:   Stream,
	stable:   [dynamic]u8,
	pending:  [dynamic]u8,
	addition: int, // where it starts in `stable`
	update:   Html_Update,
}

html_session_init :: proc(s: ^Html_Session, allocator := context.allocator) {
	s^ = {}
	stream_init(&s.stream, allocator)
	s.stable.allocator = allocator
	s.pending.allocator = allocator
}

html_session_destroy :: proc(s: ^Html_Session) {
	stream_destroy(&s.stream)
	delete(s.stable)
	delete(s.pending)
	s^ = {}
}

// Render the whole input so far. `c` only does the work, so sessions of one thread can share
// it. After an error the session keeps its state.
html_session_render :: proc(
	s: ^Html_Session,
	c: ^Context,
	input: string,
	options := Options{},
) -> (
	update: Html_Update,
	err: Error,
) {
	config := config_from_options(options)
	config.skip_html = true
	config.boundary = true
	reset, unchanged := stream_parse(&s.stream, c, input, config) or_return
	if unchanged do return s.update, .None
	html_blocks(c)
	if reset do clear(&s.stable)
	s.addition = len(s.stable)
	split := 0
	if stream_finish(&s.stream, c, config.allowed != nil ? c.allow_safe : c.boundary_in) {
		split = c.boundary_out
		append(&s.stable, ..c.out[:split])
	}
	clear(&s.pending)
	append(&s.pending, ..c.out[split:])
	s.update = {
		stable   = string(s.stable[:]),
		addition = string(s.stable[s.addition:]),
		pending  = string(s.pending[:]),
		reset    = reset,
		revision = s.update.revision + 1,
	}
	return s.update, .None
}

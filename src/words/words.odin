// Ported from pierre/packages/words/{src/words.wat,lib/core.ts,lib/types.ts} (Apache-2.0)
package words

import "core:strings"

Error :: enum {
	None,
	Input_Too_Large, // more than MAX_INPUT bytes
	Invalid_Allowed_Tag,
	Invalid_Allowed_Attribute,
	Invalid_Island_Name,
	Conflicting_Filters, // both `allowed_elements` and `disallowed_elements`
}

// Options of every output.
Options :: struct {
	// Complete common unfinished inline syntax of a growing input.
	incomplete:   bool,
	// Let `*` and `~` emphasis open and close next to Chinese, Japanese, and Korean text, as
	// markdown-cjk-friendly does.
	cjk:          bool,
	// Read `$…$`, `$$…$$`, `$$` blocks, and `math` code blocks as math.
	math:         bool,
	// With `math`: show formulas as code.
	math_as_code: bool,
	// Drop raw HTML. The tree has no nodes for raw text, so it always drops what `allowed` does
	// not keep.
	skip_html:    bool,
	// Raw HTML tags to keep; overrides `skip_html`. Other tags, comments, and attributes are
	// dropped. Borrowed during a call.
	allowed:      ^Allowed_Html,
	// Show raw HTML as text; an HTML block becomes a paragraph of its source, without Markdown
	// inside it. Overrides `skip_html` and `allowed`.
	escape_html:  bool,
	// Parse a leading YAML frontmatter block to JSON.
	frontmatter:  bool,
}

@(private)
config_from_options :: proc(o: Options) -> Config {
	allowed := o.escape_html ? nil : o.allowed
	return {
		frontmatter = o.frontmatter,
		skip_html = o.skip_html || allowed != nil || o.escape_html,
		incomplete = o.incomplete,
		cjk = o.cjk,
		math = o.math,
		math_as_code = o.math_as_code,
		escape_html = o.escape_html,
		allowed = allowed,
	}
}

// Load `input` and analyze its blocks. Afterwards `c.recs` can be walked.
@(private)
context_parse :: proc(c: ^Context, input: string, config: Config) -> Error {
	if len(input) > MAX_INPUT do return .Input_Too_Large
	c.config = config
	resize(&c.text, INPUT + len(input) + SLACK)
	for &b in c.text[:INPUT] do b = 0
	copy(c.text[INPUT:], input)
	c.eof = INPUT + u32(len(input))
	c.input_end = c.eof
	c.completed = false
	c.has_placeholder = false
	c.repair_closed_label = false
	safe_end, first_item_block := analyze(c)
	// Completion reads the finished block structure and definitions. When it changes the input,
	// those are stale, so analyze the repaired input.
	if config.incomplete && complete(c, first_item_block) {
		c.completed = true
		safe_end, _ = analyze(c)
	}
	c.boundary_in = safe_end
	return .None
}

@(private)
context_render :: proc(c: ^Context, input: string, config: Config) -> Error {
	context_parse(c, input, config) or_return
	html_blocks(c)
	if config.allowed != nil do c.boundary_in = c.allow_safe
	return .None
}

// Render Markdown to HTML. Raw HTML passes through, with the GFM tag filter, unless an option
// changes that. `html` is borrowed until the next use of `c`.
render_to_html :: proc(c: ^Context, input: string, options := Options{}) -> (html: string, err: Error) {
	context_render(c, input, config_from_options(options)) or_return
	return string(c.out[:]), .None
}

// The frontmatter of the last document as JSON, false when it has none or when the option was
// off. Any JSON value is possible, usually an object. Borrowed until the next use of `c`.
frontmatter_json :: proc(c: ^Context) -> (json: string, ok: bool) {
	return string(c.meta[:]), c.has_meta
}

// Render once, with a parser of its own. The caller owns the result.
markdown_to_html :: proc(
	input: string,
	options := Options{},
	allocator := context.allocator,
) -> (
	html: string,
	err: Error,
) {
	c := new(Context, allocator)
	defer free(c, allocator)
	context_init(c, 0, allocator)
	defer context_destroy(c)
	out := render_to_html(c, input, options) or_return
	return strings.clone(out, allocator), .None
}

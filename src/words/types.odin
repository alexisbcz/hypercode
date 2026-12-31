// Ported from pierre/packages/words/src/{types,record,memory,out}.wat (Apache-2.0)

// A CommonMark 0.31.2 and GFM 0.29 engine with streaming, math and frontmatter.
//
// `Context` holds all parser state, so each thread can own one. Block analysis turns the
// input into flat records; inline analysis turns the content of one record into marks. The
// tree builder (tree_build.odin) and the HTML writer (html.odin) both walk those.
//
// Positions are byte offsets into `Context.text`, never pointers, because the text moves
// when rebuilt content grows it. Offset 0 always means "none": the input starts at INPUT,
// which also makes looking behind the first byte safe.
package words

import "base:runtime"

INPUT :: 16

// Zero bytes kept after the input and after rebuilt content, for lookahead.
@(private)
SLACK :: 64

// The longest input, in bytes: the limit of the packed WASM line records upstream.
MAX_INPUT :: 1 << 30 - 262144 - 65536

// CommonMark sets no limit on container nesting; this is upstream's.
@(private)
NEST :: 250

@(private)
MAX_TABLE_AUTO_CELLS :: 524288

@(private)
Block_Type :: enum u8 {
	None,
	Quote,
	Ul,
	Ol,
	Li,
	Hr,
	Heading,
	Code,
	Html,
	P,
	Table,
	Linkdef,
	Footnote,
}

@(private)
Record_Flag :: enum u8 {
	Opener,
	Closer,
	Loose,
	Fenced,
	Task,
	Task_Done,
	Math, // a code record from a `$$` fence
	Joined_Lines, // a paragraph line that holds several source lines
	Plain_Inline, // block scanning proved that the content is literal text
	Boundary, // an empty record at a safe append boundary, with the input length in `data`
}

@(private)
Record_Flags :: bit_set[Record_Flag;u16]

// A line of a leaf block. It can cover several source lines separated by LF.
@(private)
Line :: struct {
	beg, end: u32,
	pad:      u32, // spaces left by a partly consumed tab
}

// One block, or the opener or closer of a container. `data` and `aux` hold: the start number
// of an ordered list; the level of a heading; the info string range of a code block; the
// column count of a table; the destination and title lengths of a link definition; the
// number and the reference count of a footnote.
@(private)
Record :: struct {
	type:      Block_Type,
	flags:     Record_Flags,
	data, aux: u32,
	line0:     u32, // index of the first line in `Context.lines`
	n_lines:   u32,
	pool:      u32, // alignments of a table; label, destination and title of a definition
	label_len: u32,
	hash:      u32,
	def_next:  u32, // the next definition in source order
}

@(private)
Container_Flag :: enum u8 {
	Last_Line_Blank,
	Last_Child_Ends_Blank,
	Blank_Pending, // a block inside one of the list's items ended blank
	Loose,
}

@(private)
Container :: struct {
	type:     Block_Type,
	ch:       u8,
	flags:    bit_set[Container_Flag;u8],
	indent:   u32,
	rec:      u32,
	line:     u32, // end of the line that opened it
	children: u32,
}

Alignment :: enum u8 {
	None,
	Left,
	Center,
	Right,
}

@(private)
Mark_Type :: enum u8 {
	None,
	Bracket,
	Emph,
	Code,
	Autolink,
	Raw_Html,
	Entity,
	Escape,
	Soft_Break,
	Hard_Break,
	Link_Open,
	Link_Close,
	Ext_Link,
	Footnote,
	Math,
	Directive,
}

@(private)
Mark_Flag :: enum u8 {
	Can_Open,
	Can_Close,
	Image,
	In_List, // linked into the delimiter list
	Has_Title,
	Pending, // a display-only link whose destination has not arrived
}

// An inline construct. Positions are content offsets.
@(private)
Mark :: struct {
	type:       Mark_Type,
	flags:      bit_set[Mark_Flag;u8],
	ch:         u8, // the character of a delimiter run, or 1 or 2 `$` of math
	beg, end:   u32,
	rem:        u32, // delimiters of the run that are not used yet
	// Delimiter list links, -1 at the ends. `open_head` and `close_tail` are 1-based tags.
	prev, next: i32,
	open_head:  u32,
	close_tail: u32, // tail of the circular list of closing tags
	data:       i32, // payload: code start, entity value, closer index, autolink kind, ...
	// Link details of a Link_Close mark.
	url_beg:    u32,
	url_end:    u32,
	title_beg:  u32,
	title_end:  u32,
	def:        u32,
}

@(private)
Tag_Kind :: enum u8 {
	None,
	Em,
	Strong,
	Del,
}

// An opening or closing emphasis tag; `next` is a 1-based index into `Context.tags`.
@(private)
Tag :: struct {
	kind: Tag_Kind,
	next: u32,
}

@(private)
Bracket :: struct {
	mark:   u32,
	delim:  i32, // the last delimiter below the bracket
	image:  bool,
	active: bool,
	nested: bool, // another bracket opened inside it
}

@(private)
Render_Level :: struct {
	type:  Block_Type,
	tight: bool,
}

// An open element of the allowed HTML list.
@(private)
Open_Element :: struct {
	entry:  int,
	depth:  int,
	inline: bool,
}

@(private)
Complete_Delim :: struct {
	ch:        u8,
	can_close: bool,
	no_closer: bool,
	mod3:      u32, // run length modulo 3
	left:      u32, // delimiters left; the closers to write in the end
	at:        u32, // content offset after the run
}

@(private)
Complete_Link_Flag :: enum u8 {
	Image,
	Not_Link, // inside a link
	Footnote, // `[^`: maybe a footnote, never a pending link
	Lost_Opener, // a closer in its text took an opener before it
	After_Math, // after open math, so never repaired
}

@(private)
Complete_Link :: struct {
	at:    u32, // content offset after the `[`
	depth: u32, // emphasis depth there
	flags: bit_set[Complete_Link_Flag;u8],
}

// Asks for the final markup of the HTML renderer (html_render.odin) instead of plain HTML.
@(private)
Format_Flag :: enum u8 {
	On, // tags name themselves in `data-markdown`, links pass the URL rules
	Numbers, // code blocks show line numbers
	Copy, // code blocks have a copy button
	Download, // code blocks have a download button
	Active, // the stream is active, so the open fence shows as incomplete
}

@(private)
Format_Flags :: bit_set[Format_Flag;u8]

@(private)
Config :: struct {
	frontmatter:    bool,
	skip_html:      bool,
	boundary:       bool, // a session render: mark an open fence
	incomplete:     bool,
	cjk:            bool,
	math:           bool,
	math_as_code:   bool, // with `math`: show formulas as code, as the no-math build does
	escape_html:    bool,
	allowed:        ^Allowed_Html, // nil for no list
	format:         Format_Flags,
	id_prefix:      string, // already escaped
	html:           ^Html_Options, // of formatted output
	inline_islands: []string,
}

// All state of one parser. One thread at a time may use it.
Context :: struct {
	allocator:                  runtime.Allocator,
	config:                     Config,
	hash_seed:                  u32,
	// The input at INPUT, then at `scratch_base` content rebuilt from several ranges.
	text:                       [dynamic]u8,
	scratch_base:               u32,
	src:                        u32, // start of the markdown, past any frontmatter
	eof:                        u32,
	input_end:                  u32, // `eof` before completion repaired the input
	recs:                       [dynamic]Record, // record 0 is reserved
	lines:                      [dynamic]Line,
	pool:                       [dynamic]u8,
	rec_end:                    u32,
	boundary_rec:               u32, // the first record after the safe append boundary
	// Block analysis.
	container:                  [NEST]Container,
	sp:                         int,
	leaf:                       Block_Type,
	leaf_rec:                   u32,
	leaf_blank:                 bool,
	table_auto_cells:           u32,
	plain_run_literal:          bool,
	plain_run_joined:           bool,
	all_matched:                bool,
	last_matched:               int,
	cur_level:                  int,
	closed:                     bool, // unmatched blocks are already finalized
	skip_line:                  bool, // a block start took the whole line
	idle_blank:                 bool,
	code_fence_ch:              u8,
	code_fence_n:               u32,
	code_fence_off:             u32,
	html_kind:                  int,
	math_to:                    u32,
	incomplete_code_rec:        u32,
	columns:                    [512]Alignment,
	// The line cursor.
	pos, col:                   u32,
	ptab:                       bool, // a column advance stopped inside a tab
	fns, fns_col:               u32, // the first byte that is neither space nor tab
	indent:                     u32,
	blank:                      bool,
	line_end:                   u32,
	atx_level:                  u32,
	lm_ordered:                 bool,
	lm_char:                    u8,
	lm_start:                   u32,
	hr_kill:                    u32,
	// Definitions.
	def_head, def_tail:         u32,
	def_count:                  u32,
	link_table:                 [dynamic]u32, // empty without definitions
	fn_order:                   [dynamic]u32, // footnotes in order of first reference
	fn_used:                    u32,
	label:                      [dynamic]u8,
	// Content of the leaf in inline analysis.
	content_base, content_len:  u32,
	content_input_end:          u32, // source end, also of rebuilt content
	marks:                      [dynamic]Mark,
	tags:                       [dynamic]Tag,
	delim_head, delim_tail:     i32,
	opener_bottom:              [32]u32,
	brackets:                   [256]Bracket, // a ring of the newest open brackets
	bracket_sp, bracket_lo:     int,
	tick_memo:                  [256]u32,
	tick_top:                   u32,
	scanned_backticks:          bool,
	math_at_end:                bool,
	last_mark_end:              u32,
	literal_needs_escape:       bool,
	tag_at_end:                 bool,
	html_no_close:              u8,
	link_dest_at_end:           bool,
	www_reject_before:          u32,
	// Completion.
	complete_delims:            [64]Complete_Delim,
	complete_links:             [64]Complete_Link,
	complete_closed_label_end:  u32,
	complete_placeholder:       u32,
	repair_closed_label:        bool,
	has_placeholder:            bool,
	completed:                  bool, // completion changed the input
	// Rendering.
	levels:                     [NEST]Render_Level,
	rsp:                        int,
	plain:                      int, // open images, whose labels render as alt text
	pending_task:               u8, // 1 unchecked, 2 checked
	fn_skip:                    int,
	single_line_content:        bool,
	allow_stack:                [32]Open_Element,
	allow_top:                  int,
	allow_safe:                 u32,
	allow_attrs:                [dynamic]Allowed_Attribute_Match,
	link_url_beg, link_url_end: u32,
	link_title_beg:             u32,
	link_title_end:             u32,
	link_in_content:            bool, // else the ranges are in the definition pool
	link_pending:               bool,
	cell_beg, cell_end:         u32,
	cell_next:                  u32,
	cell_unescape_pipe:         bool,
	img_drop:                   int, // output position of an image to drop, or -1
	info_word_end:              u32,
	out:                        [dynamic]u8,
	boundary_out:               int,
	partial_line:               bool, // the source ends inside a line
	boundary_in:                u32, // input length before the boundary
	opaque:                     [dynamic][2]int, // output ranges that element filters skip
	// Frontmatter.
	meta:                       [dynamic]u8,
	has_meta:                   bool,
	yl_beg, yl_end:             u32,
	yl_indent:                  i32, // -1 when no content line is left
	y_next, y_end:              u32,
	y_depth:                    int,
	math:                       Math_State,
}

// `hash_seed` should be random when documents are not trusted, so crafted reference labels
// cannot share a slot of the reference table. 0 picks the FNV-1a offset basis.
context_init :: proc(c: ^Context, hash_seed: u32 = 0, allocator := context.allocator) {
	c^ = {
		allocator = allocator,
		hash_seed = hash_seed == 0 ? 0x811c9dc5 : hash_seed,
	}
	c.text.allocator = allocator
	c.recs.allocator = allocator
	c.lines.allocator = allocator
	c.pool.allocator = allocator
	c.link_table.allocator = allocator
	c.fn_order.allocator = allocator
	c.label.allocator = allocator
	c.marks.allocator = allocator
	c.tags.allocator = allocator
	c.allow_attrs.allocator = allocator
	c.out.allocator = allocator
	c.opaque.allocator = allocator
	c.meta.allocator = allocator
	math_state_init(&c.math, allocator)
}

context_destroy :: proc(c: ^Context) {
	delete(c.text)
	delete(c.recs)
	delete(c.lines)
	delete(c.pool)
	delete(c.link_table)
	delete(c.fn_order)
	delete(c.label)
	delete(c.marks)
	delete(c.tags)
	delete(c.allow_attrs)
	delete(c.out)
	delete(c.opaque)
	delete(c.meta)
	math_state_destroy(&c.math)
	c^ = {}
}

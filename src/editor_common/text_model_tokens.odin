// Ported from vscode/src/vs/editor/common/model/textModelTokens.ts (MIT)
// Ported from vscode/src/vs/editor/common/model/tokens/abstractSyntaxTokenBackend.ts (MIT)
// Ported from vscode/src/vs/editor/common/model/tokens/tokenizerSyntaxTokenBackend.ts (MIT)
//
// Drives the live tokenizer of package `highlights` for one text model:
// - After an edit, the edited lines are tokenized at once, for at most a millisecond, so that typing does not flicker.
// - Lines that a view shows come next, as soon as the view stops scrolling.
// - The rest is done in slices while the application is idle, if a view shows the model.
// The tokenizer goes through the document in order, so it reaches far lines only after those before them. Upstream guesses the
// tokens of such lines from their indentation; here the tokenizer is fast enough to get there first.
//
// All lines at the interface to `highlights` are 0-based.
package editor_common

import "base:runtime"
import "core:slice"
import "core:time"
import "hc:base"
import "hc:highlights"

// #region Attached views

// Which lines the views of a model show.
Attached_Views :: struct {
	views:        [dynamic]^Attached_View_Impl,
	refresh_data: rawptr,
	refresh:      proc(data: rawptr, ranges: []Line_Range),
	allocator:    runtime.Allocator,
}

@(private)
Attached_View_Impl :: struct {
	owner:       ^Attached_Views,
	line_ranges: [dynamic]Line_Range, // what the view shows
	computed:    [dynamic]Line_Range, // what was refreshed last
	runner:      base.Run_Once_Scheduler,
}

// The struct must not move afterwards.
attached_views_init :: proc(a: ^Attached_Views, allocator := context.allocator) {
	a^ = {allocator = allocator}
	a.views.allocator = allocator
}

attached_views_destroy :: proc(a: ^Attached_Views) {
	for view in a.views do destroy_view(a, view)
	delete(a.views)
	a.views = nil
}

@(private = "file")
destroy_view :: proc(a: ^Attached_Views, view: ^Attached_View_Impl) {
	base.run_once_scheduler_destroy(&view.runner)
	delete(view.line_ranges)
	delete(view.computed)
	free(view, a.allocator)
}

attached_views_attach_view :: proc(a: ^Attached_Views) -> Attached_View {
	view := new(Attached_View_Impl, a.allocator)
	view.owner = a
	view.line_ranges.allocator = a.allocator
	view.computed.allocator = a.allocator
	base.run_once_scheduler_init(&view.runner, view, update_view, 50)
	append(&a.views, view)
	return {view, set_visible_lines}
}

attached_views_detach_view :: proc(a: ^Attached_Views, view: Attached_View) {
	impl := (^Attached_View_Impl)(view.data)
	if i, ok := slice.linear_search(a.views[:], impl); ok {
		unordered_remove(&a.views, i)
		destroy_view(a, impl)
	}
}

@(private = "file")
set_visible_lines :: proc(data: rawptr, visible_lines: []Visible_Lines, stabilized: bool) {
	view := (^Attached_View_Impl)(data)
	clear(&view.line_ranges)
	for l in visible_lines do append(&view.line_ranges, Line_Range{l.start_line_number, l.end_line_number + 1})
	if stabilized {
		base.run_once_scheduler_cancel(&view.runner)
		update_view(view)
	} else {
		base.run_once_scheduler_schedule(&view.runner)
	}
}

@(private = "file")
update_view :: proc(data: rawptr) {
	view := (^Attached_View_Impl)(data)
	if slice.equal(view.computed[:], view.line_ranges[:]) do return
	clear(&view.computed)
	append(&view.computed, ..view.line_ranges[:])
	if view.owner.refresh != nil do view.owner.refresh(view.owner.refresh_data, view.computed[:])
}

// #endregion

@(private = "file")
CHEAP_TOKENIZATION_LENGTH_LIMIT :: 2048

// The default of `editor.maxTokenizationLineLength`. Longer lines are shown without colours.
@(private = "file")
MAX_TOKENIZATION_LINE_LENGTH :: 20_000

@(private = "file")
EDIT_BUDGET :: 1 * time.Millisecond
@(private = "file")
VISIBLE_BUDGET :: 5 * time.Millisecond
@(private = "file")
IDLE_SLICE :: 1 * time.Millisecond

Syntax_Tokens :: struct {
	model:                         ^Text_Model,
	views:                         ^Attached_Views,
	live:                          ^highlights.Live_Tokenizer, // nil: the text stays plain
	language:                      highlights.Language_Id, // of `live`
	has_tokens:                    bool,
	background_tokenization_state: Background_Tokenization_State,
	// Called with lines whose tokens changed, sorted; borrowed.
	data:                          rawptr,
	on_did_change_tokens:          proc(data: rawptr, ranges: []Line_Number_Range),
	on_did_change_state:           proc(data: rawptr),
	on_tokens_invalidated:         proc(data: rawptr), // comes earlier than on_did_change_tokens, also during edits

	// Private.
	changed:                       [dynamic]Line_Number_Range, // not reported yet; sorted, apart from each other
	edit_depth:                    int, // no events while an edit is being processed
	idle:                          base.Disposable,
	is_idle_scheduled:             bool,
	flush:                         base.Run_Once_Scheduler,
	source_line:                   int, // the line that `source_text` holds, -1 = none
	source_text:                   []u16,
	allocator:                     runtime.Allocator,
}

// The struct must not move afterwards. Call syntax_tokens_reset when the callbacks are set.
syntax_tokens_init :: proc(s: ^Syntax_Tokens, model: ^Text_Model, views: ^Attached_Views, allocator := context.allocator) {
	s^ = {model = model, views = views, background_tokenization_state = .In_Progress, source_line = -1, allocator = allocator}
	s.changed.allocator = allocator
	base.run_once_scheduler_init(&s.flush, s, proc(data: rawptr) {
		s := (^Syntax_Tokens)(data)
		report_changes(s)
		check_finished(s)
	}, 0)
	views.refresh_data = s
	views.refresh = proc(data: rawptr, ranges: []Line_Range) {refresh_ranges((^Syntax_Tokens)(data), ranges)}
}

syntax_tokens_destroy :: proc(s: ^Syntax_Tokens) {
	s.views.refresh = nil
	cancel_idle(s)
	base.run_once_scheduler_destroy(&s.flush)
	highlights.live_tokenizer_destroy(s.live)
	delete(s.changed)
	s^ = {}
}

// Forgets all tokens and starts with the language of the model.
syntax_tokens_reset :: proc(s: ^Syntax_Tokens, language_service: ^Language_Service, language_id: string, fire_token_change_event := true) {
	cancel_idle(s)
	clear(&s.changed)
	s.has_tokens = false
	s.source_line = -1
	context.allocator = s.allocator

	language, ok := language_service_get_highlights_language(language_service, language_id)
	if ok && highlights.language_is_ported(language) && !text_model_is_too_large_for_tokenization(s.model) {
		if s.live == nil {
			s.live = highlights.live_tokenizer_create(s.allocator)
			s.live.max_line_length = MAX_TOKENIZATION_LINE_LENGTH
		}
		s.language = language
		highlights.live_tokenizer_reset(s.live, language, text_model_get_line_count(s.model), i64(s.model.version_id))
	} else if s.live != nil {
		highlights.live_tokenizer_destroy(s.live)
		s.live = nil
	}
	s.on_tokens_invalidated(s.data)
	if fire_token_change_event do s.on_did_change_tokens(s.data, {{1, text_model_get_line_count(s.model)}})
	begin_background(s)
	for view in s.views.views do refresh_ranges(s, view.line_ranges[:])
}

syntax_tokens_handle_did_change_attached :: proc(s: ^Syntax_Tokens) {
	begin_background(s)
}

// Not for flush events: those need a reset.
syntax_tokens_handle_did_change_content :: proc(s: ^Syntax_Tokens, e: Model_Content_Changed_Event) {
	s.source_line = -1
	if s.live == nil || e.is_eol_change do return // We don't have to do anything on an EOL change
	edits := make([]highlights.Text_Edit, len(e.changes))
	defer delete(edits)
	last_line := 0 // of the edited text, in the new document
	line_delta := 0
	#reverse for c, i in e.changes { // the changes come from the end to the start
		edits[i] = {c.range.start_line_number - 1, c.range.start_column - 1, c.range.end_line_number - 1, c.range.end_column - 1, base.text_units(c.text)}
		eol_count, _, _, _ := count_eol(c.text)
		last_line = max(last_line, c.range.start_line_number - 1 + line_delta + eol_count)
		line_delta += eol_count - (c.range.end_line_number - c.range.start_line_number)
	}
	move_changed(s, e.changes)
	line_count := text_model_get_line_count(s.model)
	if err := highlights.live_tokenizer_apply_edits(s.live, edits, line_count, i64(e.version_id)); err != nil {
		// The edits do not fit, which is a bug somewhere. The tokenizer recovers with a new start.
		base.on_unexpected_error(base.error_create("The tokenizer refused an edit"))
		highlights.live_tokenizer_reset(s.live, s.language, line_count, i64(e.version_id))
	}
	s.on_tokens_invalidated(s.data)
	if text_model_is_attached_to_editor(s.model) {
		s.edit_depth += 1
		run(s, {budget = EDIT_BUDGET, until_line = min(last_line + 1, line_count)})
		s.edit_depth -= 1
		begin_background(s)
	}
}

// Moves the ranges that are not reported yet with an edit.
@(private = "file")
move_changed :: proc(s: ^Syntax_Tokens, changes: []Model_Content_Change) {
	if len(s.changed) == 0 do return
	old := slice.clone(s.changed[:])
	defer delete(old)
	clear(&s.changed)
	for raw in old {
		r := raw
		for c in changes { // from the end to the start, so the later ones do not move the earlier ones
			if c.range.start_line_number > r.to_line_number do continue
			eol_count, _, _, _ := count_eol(c.text)
			delta := eol_count - (c.range.end_line_number - c.range.start_line_number)
			if c.range.end_line_number < r.from_line_number {
				r.from_line_number += delta
				r.to_line_number += delta
			} else {
				r.from_line_number = min(r.from_line_number, c.range.start_line_number)
				r.to_line_number = max(r.to_line_number, c.range.end_line_number) + delta
			}
		}
		add_changed(s, r)
	}
}

@(private = "file")
add_changed :: proc(s: ^Syntax_Tokens, raw: Line_Number_Range) {
	r := raw
	first := len(s.changed)
	for first > 0 && s.changed[first - 1].to_line_number + 1 >= r.from_line_number do first -= 1
	last := first
	for last < len(s.changed) && s.changed[last].from_line_number <= r.to_line_number + 1 {
		r.from_line_number = min(r.from_line_number, s.changed[last].from_line_number)
		r.to_line_number = max(r.to_line_number, s.changed[last].to_line_number)
		last += 1
	}
	if last > first {
		s.changed[first] = r
		remove_range(&s.changed, first + 1, last)
	} else {
		inject_at(&s.changed, first, r)
	}
}

@(private = "file")
report_changes :: proc(s: ^Syntax_Tokens) {
	if len(s.changed) == 0 || s.edit_depth > 0 do return
	// Listeners may ask for more tokens.
	ranges := s.changed
	s.changed = make([dynamic]Line_Number_Range, s.allocator)
	defer delete(ranges)
	s.on_did_change_tokens(s.data, ranges[:])
}

@(private = "file")
check_finished :: proc(s: ^Syntax_Tokens) {
	if s.live == nil || s.edit_depth > 0 || s.background_tokenization_state == .Completed do return
	if highlights.live_tokenizer_pending_from(s.live) < highlights.live_tokenizer_line_count(s.live) do return
	s.background_tokenization_state = .Completed
	s.on_did_change_state(s.data)
}

// #region Running

@(private = "file")
read_model_line :: proc(data: rawptr, line, offset: int) -> []u16 {
	s := (^Syntax_Tokens)(data)
	if s.source_line != line {
		s.source_line = line
		s.source_text = base.text_units(piece_tree_text_buffer_get_line_content(s.model.buffer, line + 1))
	}
	if offset < len(s.source_text) do return s.source_text[offset:]
	if line + 1 >= piece_tree_text_buffer_get_line_count(s.model.buffer) do return nil
	eol := base.text_units(piece_tree_text_buffer_get_eol(s.model.buffer))
	return eol[min(offset - len(s.source_text), len(eol)):]
}

// Collects what changed. Report it afterwards.
@(private = "file")
run :: proc(s: ^Syntax_Tokens, options: highlights.Run_Options) -> (done: bool) {
	s.source_line = -1
	result := highlights.live_tokenizer_run(s.live, {s, read_model_line}, options)
	s.source_line = -1
	if len(result.changed) > 0 {
		s.has_tokens = true
		for r in result.changed do add_changed(s, {r.from + 1, r.to})
		s.on_tokens_invalidated(s.data)
	}
	if s.edit_depth > 0 && len(s.changed) > 0 do base.run_once_scheduler_schedule(&s.flush)
	return result.done
}

@(private = "file")
refresh_ranges :: proc(s: ^Syntax_Tokens, ranges: []Line_Range) {
	if s.live == nil || len(ranges) == 0 do return
	line_count := text_model_get_line_count(s.model)
	for r in ranges {
		until_line := min(r.end_line_number_exclusive - 1, line_count)
		if until_line > highlights.live_tokenizer_pending_from(s.live) do run(s, {budget = VISIBLE_BUDGET, until_line = until_line})
	}
	report_changes(s)
	begin_background(s)
	check_finished(s)
}

@(private = "file")
cancel_idle :: proc(s: ^Syntax_Tokens) {
	if s.is_idle_scheduled do base.dispose(&s.idle)
	s.is_idle_scheduled = false
}

@(private = "file")
begin_background :: proc(s: ^Syntax_Tokens) {
	if s.is_idle_scheduled || s.live == nil || !text_model_is_attached_to_editor(s.model) do return
	if highlights.live_tokenizer_pending_from(s.live) >= highlights.live_tokenizer_line_count(s.live) do return
	s.is_idle_scheduled = true
	s.idle = base.run_when_global_idle(s, proc(data: rawptr, deadline: base.Idle_Deadline) {
		s := (^Syntax_Tokens)(data)
		s.is_idle_scheduled = false
		if s.live == nil || !text_model_is_attached_to_editor(s.model) do return
		for !run(s, {budget = IDLE_SLICE}) {
			if base.idle_deadline_time_remaining(deadline) < 1 do break
		}
		report_changes(s)
		begin_background(s)
		check_finished(s)
	})
}

// #endregion
// #region Queries

// Makes the tokens of all lines up to this one right, however long it takes.
syntax_tokens_force_tokenization :: proc(s: ^Syntax_Tokens, line_number: int) {
	if s.live == nil || highlights.live_tokenizer_pending_from(s.live) >= line_number do return
	run(s, {until_line = line_number})
	report_changes(s)
	check_finished(s)
}

syntax_tokens_has_accurate_tokens_for_line :: proc(s: ^Syntax_Tokens, line_number: int) -> bool {
	return s.live == nil || highlights.live_tokenizer_pending_from(s.live) >= line_number
}

syntax_tokens_is_cheap_to_tokenize :: proc(s: ^Syntax_Tokens, line_number: int) -> bool {
	if s.live == nil do return true
	pending := highlights.live_tokenizer_pending_from(s.live) + 1
	if line_number < pending do return true
	return line_number == pending && text_model_get_line_length(s.model, line_number) < CHEAP_TOKENIZATION_LENGTH_LIMIT
}

// The runs of a line as `highlights` has them, borrowed until the next change. Empty: no colours (yet).
syntax_tokens_get_runs :: proc(s: ^Syntax_Tokens, line_number: int) -> []highlights.Token_Run {
	return highlights.live_tokenizer_line(s.live, line_number - 1) if s.live != nil else nil
}

@(private = "file")
Overlay :: struct {
	tokens:    ^Syntax_Tokens,
	lines:     []string16, // stand at `at`
	at:        int, // 0-based
	replaced:  int, // that many lines of the model
}

@(private = "file")
read_overlay_line :: proc(data: rawptr, line, offset: int) -> []u16 {
	o := (^Overlay)(data)
	if line < o.at do return read_model_line(o.tokens, line, offset)
	if line >= o.at + len(o.lines) do return read_model_line(o.tokens, line - len(o.lines) + o.replaced, offset)
	text := base.text_units(o.lines[line - o.at])
	if offset < len(text) do return text[offset:]
	if o.replaced > 0 && o.at + o.replaced >= piece_tree_text_buffer_get_line_count(o.tokens.model.buffer) do return nil
	eol := base.text_units(piece_tree_text_buffer_get_eol(o.tokens.model.buffer))
	return eol[min(offset - len(text), len(eol)):]
}

// Tokenizes text that is not in the document: tells the tokenizer about an edit, lets `visit` look at the lines and takes the
// edit back. `highlights` stores the state before each line, so this costs the tokens of a few lines.
@(private = "file")
with_overlay :: proc(s: ^Syntax_Tokens, o: ^Overlay, edit, inverse: highlights.Text_Edit, data: rawptr, visit: proc(data: rawptr, line: int, runs: []highlights.Token_Run)) -> bool {
	line_count := text_model_get_line_count(s.model)
	version := s.live.version
	pending := highlights.live_tokenizer_pending_from(s.live)
	s.source_line = -1
	defer s.source_line = -1
	if err := highlights.live_tokenizer_apply_edits(s.live, {edit}, line_count + len(o.lines) - o.replaced, version); err != nil do return false
	highlights.live_tokenizer_run(s.live, {o, read_overlay_line}, {until_line = o.at + len(o.lines)})
	for i in 0 ..< len(o.lines) do visit(data, i, highlights.live_tokenizer_line(s.live, o.at + i))
	if err := highlights.live_tokenizer_apply_edits(s.live, {inverse}, line_count, version); err != nil {
		highlights.live_tokenizer_reset(s.live, s.language, line_count, version)
	}
	// Back to where it was. The line behind is looked at too: it finds that its state is the old one, which ends the work. All of
	// these lines had right tokens before and get the same again, so there is nothing to report.
	s.source_line = -1
	if until_line := min(o.at + o.replaced + 1, pending, line_count); until_line > 0 {
		highlights.live_tokenizer_run(s.live, {s, read_model_line}, {until_line = until_line})
	}
	begin_background(s)
	return true
}

// What the character would be part of. A caller that types a quote, for instance, can see whether it opens a string.
syntax_tokens_get_token_type_if_inserting_character :: proc(s: ^Syntax_Tokens, line_number, column: int, character: string16) -> Standard_Token_Type {
	if s.live == nil do return .Other
	position := text_model_validate_position(s.model, {line_number, column})
	syntax_tokens_force_tokenization(s, position.line_number)
	line := base.text_units(text_model_get_line_content(s.model, position.line_number))
	at := position.column - 1
	text := make([dynamic]u16, 0, len(line) + len(character))
	defer delete(text)
	append(&text, ..line[:at])
	append(&text, ..base.text_units(character))
	append(&text, ..line[at:])

	Result :: struct {
		column: int,
		type:   Standard_Token_Type,
	}
	result := Result{column = at}
	l := position.line_number - 1
	o := Overlay{tokens = s, lines = {string16(text[:])}, at = l, replaced = 1}
	with_overlay(
		s,
		&o,
		{l, at, l, at, base.text_units(character)},
		{l, at, l, at + len(character), nil},
		&result,
		proc(data: rawptr, _: int, runs: []highlights.Token_Run) {
			r := (^Result)(data)
			for run in runs do if int(run.end) > r.column {
				r.type = standard_token_type_of(run.type)
				return
			}
			if len(runs) > 0 do r.type = standard_token_type_of(runs[len(runs) - 1].type)
		},
	)
	return result.type
}

// Calls visit(data, i, runs) for each of the lines, tokenized as if they stood before line_number. false without a tokenizer.
syntax_tokens_tokenize_lines_at :: proc(
	s: ^Syntax_Tokens,
	line_number: int,
	lines: []string16,
	data: rawptr,
	visit: proc(data: rawptr, line: int, runs: []highlights.Token_Run),
) -> bool {
	if s.live == nil do return false
	if len(lines) == 0 do return true
	syntax_tokens_force_tokenization(s, line_number)
	eol := base.text_units(text_model_get_eol(s.model))
	text: [dynamic]u16
	defer delete(text)
	for line in lines {
		append(&text, ..base.text_units(line))
		append(&text, ..eol)
	}
	l := line_number - 1
	o := Overlay{tokens = s, lines = lines, at = l}
	return with_overlay(s, &o, {l, 0, l, 0, text[:]}, {l, 0, l + len(lines), 0, nil}, data, visit)
}

standard_token_type_of :: proc(type: highlights.Token_Type) -> Standard_Token_Type {
	switch highlights.token_class(type) {
	case .Comment: return .Comment
	case .String: return .String
	case .Regex: return .Reg_Ex
	case .Other:
	}
	return .Other
}

// #endregion
// #region Colours

// How a theme shows a kind of token.
Token_Style :: struct {
	foreground: Maybe(base.Color), // nil: the default foreground
	font_style: Font_Style,
}

@(private = "file")
token_font_styles: [highlights.Token_Type]Font_Style

// The colour map starts with nothing, the default foreground and the default background. Then come the types of tokens, then
// colours that others may use for semantic tokens.
@(private = "file")
FIRST_TOKEN_COLOR :: 3

FIRST_SEMANTIC_TOKEN_COLOR :: Color_Id(FIRST_TOKEN_COLOR + len(highlights.Token_Type))

// Sets the colours and font styles of all models and tells the views. Call it when the theme changes. semantic_colors get the
// ids from FIRST_SEMANTIC_TOKEN_COLOR on; ids have 9 bits.
set_token_theme :: proc(default_foreground, default_background: base.Color, styles: [highlights.Token_Type]Token_Style, semantic_colors: []base.Color = nil) {
	assert(int(FIRST_SEMANTIC_TOKEN_COLOR) + len(semantic_colors) <= 512)
	colors := make([dynamic]base.Color)
	defer delete(colors)
	append(&colors, base.Color{}, default_foreground, default_background)
	for style, type in styles {
		append(&colors, style.foreground.? or_else default_foreground)
		token_font_styles[type] = style.font_style
	}
	append(&colors, ..semantic_colors)
	tokenization_registry_set_color_map(&tokenization_registry, colors[:])
}

// The metadata of a run, for a language id of the codec.
token_metadata_of_run :: proc(type: highlights.Token_Type, language_id: Language_Id) -> u32 {
	foreground := u32(Color_Id.Default_Foreground) if type == .None else FIRST_TOKEN_COLOR + u32(type)
	return(
		u32(language_id) << METADATA_LANGUAGEID_OFFSET |
		u32(standard_token_type_of(type)) << METADATA_TOKEN_TYPE_OFFSET |
		METADATA_BALANCED_BRACKETS_MASK |
		u32(transmute(u8)token_font_styles[type]) << METADATA_FONT_STYLE_OFFSET |
		foreground << METADATA_FOREGROUND_OFFSET |
		u32(Color_Id.Default_Background) << METADATA_BACKGROUND_OFFSET \
	)
}

// #endregion

// Ported from vscode/src/vs/editor/contrib/suggest/browser/completionModel.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:slice"
import "hc:base"
import ec "hc:editor_common"

Completion_Line_Context :: struct {
	leading_line_content:  string16,
	character_count_delta: int,
}

@(private = "file")
Refilter :: enum u8 {
	Nothing,
	All,
	Incr,
}

// Sorted, filtered completion view model. Reference counted, holds a reference to each item.
Completion_Model :: struct {
	refs:                int,
	all_items:           []^Suggest_Item,
	column:              int,
	word_distance:       ^Word_Distance, // nil: no locality bonus
	filter_graceful:     bool,
	snippet_suggestions: ec.Snippet_Suggestions,
	fuzzy_score_options: base.Fuzzy_Score_Options,
	clipboard_text:      Maybe(string16), // owned

	line_context:        Completion_Line_Context, // owned text
	refilter_kind:       Refilter,
	filtered_items:      []^Suggest_Item,
	has_filtered_items:  bool,
	items_by_provider:   [dynamic]Suggest_Reuse, // in the order of the items
	label_len:           int, // `stats.pLabelLen`
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// Clones what it keeps.
completion_model_create :: proc(
	items: []^Suggest_Item,
	column: int,
	line_context: Completion_Line_Context,
	word_distance: ^Word_Distance,
	options: ^ec.Internal_Suggest_Options,
	snippet_suggestions: ec.Snippet_Suggestions,
	fuzzy_score_options := base.FUZZY_SCORE_OPTIONS_DEFAULT,
	clipboard_text: Maybe(string16) = nil,
) -> ^Completion_Model {
	m := new(Completion_Model, heap())
	m^ = {
		refs                = 1,
		all_items           = slice.clone(items, heap()),
		column              = column,
		word_distance       = word_distance_retain(word_distance),
		filter_graceful     = options.filter_graceful,
		snippet_suggestions = snippet_suggestions,
		fuzzy_score_options = fuzzy_score_options,
		line_context        = {base.text_clone(line_context.leading_line_content, heap()), line_context.character_count_delta},
		refilter_kind       = .All,
	}
	if text, ok := clipboard_text.?; ok do m.clipboard_text = base.text_clone(text, heap())
	m.items_by_provider.allocator = heap()
	for item in items do suggest_item_retain(item)
	return m
}

completion_model_retain :: proc(m: ^Completion_Model) -> ^Completion_Model {
	if m != nil do m.refs += 1
	return m
}

completion_model_release :: proc(m: ^Completion_Model) {
	if m == nil do return
	m.refs -= 1
	assert(m.refs >= 0)
	if m.refs > 0 do return
	forget_words(m)
	for item in m.all_items do suggest_item_release(item)
	delete(m.all_items, heap())
	delete(m.filtered_items, heap())
	clear_providers(m)
	delete(m.items_by_provider)
	base.text_delete_utf16(m.line_context.leading_line_content, heap())
	if text, ok := m.clipboard_text.?; ok do base.text_delete_utf16(text, heap())
	word_distance_release(m.word_distance)
	free(m, heap())
}

// The words of the items point into the line of this model, unless another model has scored the item since.
@(private = "file")
forget_words :: proc(m: ^Completion_Model) {
	line := uintptr(raw_data(m.line_context.leading_line_content))
	end := line + uintptr(len(m.line_context.leading_line_content) * size_of(u16))
	for item in m.all_items {
		word := uintptr(raw_data(item.word))
		if len(item.word) == 0 || word >= line && word < end do item.word = ""
	}
}

@(private = "file")
clear_providers :: proc(m: ^Completion_Model) {
	for entry in m.items_by_provider do delete(entry.items, heap())
	clear(&m.items_by_provider)
}

completion_model_set_line_context :: proc(m: ^Completion_Model, value: Completion_Line_Context) {
	if m.line_context == value do return
	m.refilter_kind = .Incr if m.line_context.character_count_delta < value.character_count_delta && m.has_filtered_items else .All
	forget_words(m)
	base.text_delete_utf16(m.line_context.leading_line_content, heap())
	m.line_context = {base.text_clone(value.leading_line_content, heap()), value.character_count_delta}
}

// Borrowed until the line context changes.
completion_model_items :: proc(m: ^Completion_Model) -> []^Suggest_Item {
	ensure_cached_state(m)
	return m.filtered_items
}

// The valid items that the last filtering looked at. Borrowed until the line context changes.
completion_model_get_items_by_provider :: proc(m: ^Completion_Model) -> []Suggest_Reuse {
	ensure_cached_state(m)
	return m.items_by_provider[:]
}

completion_model_has_incomplete_provider :: proc(m: ^Completion_Model) -> bool {
	for entry in completion_model_get_items_by_provider(m) do if len(entry.items) > 0 && entry.items[0].container.incomplete do return true
	return false
}

// The length of the longest label.
completion_model_label_length :: proc(m: ^Completion_Model) -> int {
	ensure_cached_state(m)
	return m.label_len
}

@(private = "file")
ensure_cached_state :: proc(m: ^Completion_Model) {
	if m.refilter_kind == .Nothing do return
	temp := context.temp_allocator

	By_Provider :: struct {
		provider: ^ec.Completion_Item_Provider,
		items:    [dynamic]^Suggest_Item,
	}
	providers := make([dynamic]By_Provider, temp)
	label_lengths := make([dynamic]int, temp)

	line := m.line_context.leading_line_content
	character_count_delta := m.line_context.character_count_delta
	word, word_low: string16

	// incrementally filter less
	source := m.all_items if m.refilter_kind == .All else m.filtered_items
	target := make([dynamic]^Suggest_Item, 0, len(source), heap())

	// picks a score function based on the number of items that we have to score/filter and based on the user-configuration
	score: base.Fuzzy_Scorer = fuzzy if !m.filter_graceful || len(source) > 2000 else graceful

	for item, i in source {
		if item.is_invalid do continue // SKIP invalid items

		// keep all items by their provider
		slot := -1
		for entry, j in providers do if entry.provider == item.provider do slot = j
		if slot < 0 {
			slot = len(providers)
			append(&providers, By_Provider{item.provider, make([dynamic]^Suggest_Item, temp)})
		}
		append(&providers[slot].items, item)

		// 'word' is that remainder of the current line that we filter and score against. In theory each suggestion uses a different word, but
		// in practice not - that's why we cache
		overwrite_before := item.position.column - item.edit_start.column
		word_len := max(overwrite_before + character_count_delta - (item.position.column - m.column), 0)
		if len(word) != word_len {
			word = line[max(len(line) - word_len, 0):]
			word_low = base.text_to_lower_case(word, temp)
		}

		// remember the word against which this item was scored
		item.word = word

		// skip word characters that are whitespace until we have hit the replace range (overwriteBefore)
		word_pos := 0
		for word_pos < min(overwrite_before, len(word)) && (word[word_pos] == ' ' || word[word_pos] == '\t') do word_pos += 1

		if word_pos >= word_len {
			// when there is nothing to score against, don't event try to do. Use a const rank and rely on the fallback-sort using the initial
			// sort order. use a score of `-100` because that is out of the bound of values `fuzzyScore` will return.
			// the wordPos at which scoring starts can also be the whole word and then the same rules as not having a word apply
			suggest_item_set_score(item, base.FUZZY_SCORE_DEFAULT)

		} else if filter_text := item.completion.filter_text; len(filter_text) > 0 {
			// when there is a `filterText` it must match the `word`. if it matches we check with the label to compute highlights and if that
			// doesn't yield a result we have no highlights, despite having the match
			match := score(word, word_low, word_pos, filter_text, item.filter_text_low, 0, m.fuzzy_score_options, heap()) or_continue // NO match
			if base.compare_ignore_case(filter_text, item.text_label) != 0 {
				// re-run the scorer on the label in the hope of a result BUT use the rank of the filterText-match
				rank := match.score
				base.fuzzy_score_destroy(match, heap())
				match = base.any_score(word, word_low, word_pos, item.text_label, item.label_low, 0, heap())
				match.score = rank // use score from filterText
			}
			// else filterText and label are actually the same -> use good highlights
			suggest_item_set_score(item, match)

		} else {
			// by default match `word` against the `label`
			match := score(word, word_low, word_pos, item.text_label, item.label_low, 0, m.fuzzy_score_options, heap()) or_continue // NO match
			suggest_item_set_score(item, match)
		}

		item.idx = i
		item.distance = word_distance_distance(m.word_distance, item.position, &item.completion)
		append(&target, item)

		// update stats
		append(&label_lengths, len(item.text_label))
	}

	switch m.snippet_suggestions {
	case .Top: slice.sort_by(target[:], proc(a, b: ^Suggest_Item) -> bool {
		if (a.completion.kind == .Snippet) != (b.completion.kind == .Snippet) do return a.completion.kind == .Snippet
		return is_before(a, b)
	})
	case .Bottom: slice.sort_by(target[:], proc(a, b: ^Suggest_Item) -> bool {
		if (a.completion.kind == .Snippet) != (b.completion.kind == .Snippet) do return b.completion.kind == .Snippet
		return is_before(a, b)
	})
	case .Inline, .None: slice.sort_by(target[:], is_before)
	}

	clear_providers(m)
	for entry in providers do append(&m.items_by_provider, Suggest_Reuse{entry.provider, slice.clone(entry.items[:], heap())})
	delete(m.filtered_items, heap())
	m.filtered_items = target[:]
	m.has_filtered_items = true
	m.refilter_kind = .Nothing

	// Upstream picks index n - .85 of the sorted lengths, which is the last one
	slice.sort(label_lengths[:])
	m.label_len = label_lengths[len(label_lengths) - 1] if len(label_lengths) > 0 else 0
}

@(private = "file")
fuzzy :: proc(pattern, low_pattern: string16, pattern_pos: int, word, low_word: string16, word_pos: int, options: base.Fuzzy_Score_Options, allocator: runtime.Allocator) -> (base.Fuzzy_Score, bool) {
	return base.fuzzy_score(pattern, low_pattern, pattern_pos, word, low_word, word_pos, options, allocator)
}

@(private = "file")
graceful :: proc(pattern, low_pattern: string16, pattern_pos: int, word, low_word: string16, word_pos: int, options: base.Fuzzy_Score_Options, allocator: runtime.Allocator) -> (base.Fuzzy_Score, bool) {
	return base.fuzzy_score_graceful_aggressive(pattern, low_pattern, pattern_pos, word, low_word, word_pos, options, allocator)
}

// A total order, because every index occurs once.
@(private = "file")
is_before :: proc(a, b: ^Suggest_Item) -> bool {
	if a.score.score != b.score.score do return a.score.score > b.score.score
	if a.distance != b.distance do return a.distance < b.distance
	return a.idx < b.idx
}

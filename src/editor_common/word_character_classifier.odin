// Ported from vscode/src/vs/editor/common/core/wordCharacterClassifier.ts (MIT)
package editor_common

import "base:runtime"
import "core:strings"
import "hc:base"
import "hc:regex"

Word_Character_Class :: enum u8 {
	Regular        = 0,
	Whitespace     = 1,
	Word_Separator = 2,
}

Word_Character_Classifier :: struct {
	using classifier:       Character_Classifier(Word_Character_Class),
	intl_segmenter_locales: []string,
	segmenter:              base.Intl_Segmenter, // only if there are locales
	cached_line:            string16,
	cached_segments:        []base.Intl_Segment_Data, // borrows cached_line
	has_cached_line:        bool,
}

word_character_classifier_get :: proc(c: ^Word_Character_Classifier, char_code: int) -> Word_Character_Class {
	return character_classifier_get(&c.classifier, char_code)
}

// Use get_map_for_word_separators, which keeps one per configuration.
@(private = "file")
classifier_create :: proc(word_separators: string, intl_segmenter_locales: []string) -> ^Word_Character_Classifier {
	heap := runtime.heap_allocator()
	c := new(Word_Character_Classifier, heap)
	character_classifier_init(&c.classifier, Word_Character_Class.Regular, heap)
	c.intl_segmenter_locales = make([]string, len(intl_segmenter_locales), heap)
	for l, i in intl_segmenter_locales do c.intl_segmenter_locales[i] = strings.clone(l, heap)
	if len(intl_segmenter_locales) > 0 do c.segmenter = base.intl_segmenter_create(c.intl_segmenter_locales)

	separators := base.string_to_utf16(word_separators, context.temp_allocator)
	for u in base.text_units(separators) do character_classifier_set(&c.classifier, int(u), Word_Character_Class.Word_Separator)
	character_classifier_set(&c.classifier, ' ', Word_Character_Class.Whitespace)
	character_classifier_set(&c.classifier, '\t', Word_Character_Class.Whitespace)
	return c
}

// The segment points into a copy of the line, which lives until the next call with another line.
word_character_classifier_find_prev_intl_word_before_or_at_offset :: proc(
	c: ^Word_Character_Classifier,
	line: string16,
	offset: int,
) -> (
	word: base.Intl_Segment_Data,
	ok: bool,
) {
	for segment in intl_words_on_line(c, line) {
		if segment.index > offset do break
		word, ok = segment, true
	}
	return
}

word_character_classifier_find_next_intl_word_at_or_after_offset :: proc(
	c: ^Word_Character_Classifier,
	line: string16,
	offset: int,
) -> (
	word: base.Intl_Segment_Data,
	ok: bool,
) {
	for segment in intl_words_on_line(c, line) {
		if segment.index >= offset do return segment, true
	}
	return
}

@(private = "file")
intl_words_on_line :: proc(c: ^Word_Character_Classifier, line: string16) -> []base.Intl_Segment_Data {
	if len(c.intl_segmenter_locales) == 0 do return nil
	if c.has_cached_line && c.cached_line == line do return c.cached_segments

	heap := runtime.heap_allocator()
	delete(c.cached_segments, heap)
	base.text_delete_utf16(c.cached_line, heap)
	c.has_cached_line = true
	c.cached_line = base.text_clone(line, heap)
	segments := base.intl_segmenter_segment(c.segmenter, c.cached_line, context.temp_allocator)
	words := make([dynamic]base.Intl_Segment_Data, 0, len(segments), heap)
	for s in segments do if s.is_word_like do append(&words, s)
	shrink(&words)
	c.cached_segments = words[:]
	return c.cached_segments
}

// For whole-word searches with package regex. Valid as long as the classifier.
word_character_classifier_separators :: proc(c: ^Word_Character_Classifier) -> regex.Word_Separators {
	return {c, proc(data: rawptr, unit: u16) -> bool {
			return character_classifier_get(&(cast(^Word_Character_Classifier)data).classifier, int(unit)) == .Regular
		}}
}

@(private = "file")
classifiers: map[string]^Word_Character_Classifier

// The result lives forever: an application sees a handful of configurations. (Upstream keeps the last 10 and relies on garbage
// collection for the rest.) Main thread only.
get_map_for_word_separators :: proc(word_separators: string, intl_segmenter_locales: []string) -> ^Word_Character_Classifier {
	locales := strings.join(intl_segmenter_locales, ",", context.temp_allocator)
	key := strings.concatenate({word_separators, "/", locales}, context.temp_allocator)
	if existing, ok := classifiers[key]; ok do return existing
	heap := runtime.heap_allocator()
	if classifiers.allocator.procedure == nil do classifiers.allocator = heap
	c := classifier_create(word_separators, intl_segmenter_locales)
	classifiers[strings.clone(key, heap)] = c
	return c
}

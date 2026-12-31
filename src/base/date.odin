// Ported from vscode/src/vs/base/common/date.ts (MIT)
//
// The parts of `safeIntl` that the product uses. The implementations are in date_<os>.odin:
//   intl_default_locale(allocator)                      BCP 47 tag of the user's language, owned by the caller
//   intl_collator_create(options), _compare, _destroy   `new Intl.Collator(undefined, options)`
//   intl_segmenter_supports_locale(tag)                 `Intl.Segmenter.supportedLocalesOf(tag).length > 0`
//   intl_segmenter_create(locales), _segment, _destroy  `new Intl.Segmenter(locales, { granularity: 'word' })`
// Like upstream, creation never fails: a bad locale falls back to the default one.
package base

// Which differences between strings count.
Intl_Sensitivity :: enum u8 {
	Variant, // base letters, accents and case (default)
	Base, // only base letters: a ≠ b, a = á, a = A
	Accent, // a ≠ b, a ≠ á, a = A
	Case, // a ≠ b, a = á, a ≠ A
}

Intl_Collator_Options :: struct {
	numeric:     bool, // "2" < "10"
	sensitivity: Intl_Sensitivity,
}

Intl_Segment_Data :: struct {
	segment:      string16, // borrowed from the segmented text
	index:        int,
	is_word_like: bool,
}

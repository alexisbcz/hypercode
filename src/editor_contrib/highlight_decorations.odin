// Ported from vscode/src/vs/editor/contrib/wordHighlighter/browser/highlightDecorations.ts (MIT)
package editor_contrib

import "core:fmt"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
write_options, text_options, regular_options, selection_options, selection_options_no_overview: ^ec.Model_Decoration_Options

// Called by register_word_highlighter.
@(private)
highlight_decorations_register :: proc() {
	Defaults :: platform.Color_Defaults
	color := platform.register_color
	contrast_only := #partial Defaults{.High_Contrast_Dark = platform.ACTIVE_CONTRAST_BORDER, .High_Contrast_Light = platform.ACTIVE_CONTRAST_BORDER}
	color("editor.wordHighlightBackground", #partial Defaults{.Dark = "#575757B8", .Light = "#57575740"}, "Background color of a symbol during read-access, like reading a variable. The color must not be opaque so as not to hide underlying decorations.", true)
	color("editor.wordHighlightStrongBackground", #partial Defaults{.Dark = "#004972B8", .Light = "#0e639c40"}, "Background color of a symbol during write-access, like writing to a variable. The color must not be opaque so as not to hide underlying decorations.", true)
	color("editor.wordHighlightTextBackground", "editor.wordHighlightBackground", "Background color of a textual occurrence for a symbol. The color must not be opaque so as not to hide underlying decorations.", true)
	color("editor.wordHighlightBorder", contrast_only, "Border color of a symbol during read-access, like reading a variable.")
	color("editor.wordHighlightStrongBorder", contrast_only, "Border color of a symbol during write-access, like writing to a variable.")
	color("editor.wordHighlightTextBorder", "editor.wordHighlightBorder", "Border color of a textual occurrence for a symbol.")
	color("editorOverviewRuler.wordHighlightForeground", "#A0A0A0CC", "Overview ruler marker color for symbol highlights. The color must not be opaque so as not to hide underlying decorations.", true)
	color("editorOverviewRuler.wordHighlightStrongForeground", "#C0A0C0CC", "Overview ruler marker color for write-access symbol highlights. The color must not be opaque so as not to hide underlying decorations.", true)
	color("editorOverviewRuler.wordHighlightTextForeground", platform.OVERVIEW_RULER_SELECTION_HIGHLIGHT_FOREGROUND, "Overview ruler marker color of a textual occurrence for a symbol. The color must not be opaque so as not to hide underlying decorations.", true)

	register :: proc(description, class_name, ruler_color: string) -> ^ec.Model_Decoration_Options {
		options := ec.Model_Decoration_Options{description = description, stickiness = .Never_Grows_When_Typing_At_Edges, class_name = class_name}
		if ruler_color != "" {
			options.overview_ruler = &ec.Model_Decoration_Overview_Ruler_Options{color = platform.theme_color_from_id(ruler_color), position = .Center}
			options.minimap = &ec.Model_Decoration_Minimap_Options{color = platform.theme_color_from_id(platform.MINIMAP_SELECTION_OCCURRENCE_HIGHLIGHT), position = .Inline}
		}
		return ec.model_decoration_options_register(options)
	}
	write_options = register("word-highlight-strong", "wordHighlightStrong", "editorOverviewRuler.wordHighlightStrongForeground")
	text_options = register("word-highlight-text", "wordHighlightText", "editorOverviewRuler.wordHighlightTextForeground")
	selection_options = register("selection-highlight-overview", "selectionHighlight", platform.OVERVIEW_RULER_SELECTION_HIGHLIGHT_FOREGROUND)
	selection_options_no_overview = register("selection-highlight", "selectionHighlight", "")
	regular_options = register("word-highlight", "wordHighlight", "editorOverviewRuler.wordHighlightForeground")

	_ = platform.register_theming_participant(nil, proc(_: rawptr, theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector) {
		color, ok := platform.color_theme_get_color(theme, platform.EDITOR_SELECTION_HIGHLIGHT).?
		if !ok do return
		value := base.color_to_string(base.color_transparent(color, 0.5), context.temp_allocator)
		collector.add_rule(collector.data, fmt.tprintf(".monaco-editor .selectionHighlight {{ background-color: %s; }}", value))
	})
}

get_highlight_decoration_options :: proc(kind: ec.Document_Highlight_Kind) -> ^ec.Model_Decoration_Options {
	switch kind {
	case .Write: return write_options
	case .Text: return text_options
	case .Read:
	}
	return regular_options
}

// Show in the overview ruler only if the model has no semantic highlighting.
get_selection_highlight_decoration_options :: proc(has_semantic_highlights: bool) -> ^ec.Model_Decoration_Options {
	return selection_options_no_overview if has_semantic_highlights else selection_options
}

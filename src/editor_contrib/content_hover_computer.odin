// Ported from vscode/src/vs/editor/contrib/hover/browser/contentHoverComputer.ts (MIT)
package editor_contrib

import eb "hc:editor_browser"
import ec "hc:editor_common"

@(private = "file")
get_line_decorations :: proc(editor: ^eb.Code_Editor, anchor: Hover_Anchor) -> []ec.Model_Decoration {
	if anchor.type != .Range && !anchor.supports_marker_hover do return nil
	model := eb.code_editor_get_model(editor)
	line_number := anchor.range.start_line_number
	if line_number > ec.text_model_get_line_count(model) do return nil // invalid line
	max_column := ec.text_model_get_line_max_column(model, line_number)

	decorations := eb.code_editor_get_line_decorations(editor, line_number, context.temp_allocator)
	count := 0
	for d in decorations {
		if !d.options.is_whole_line {
			start_column := d.range.start_column if d.range.start_line_number == line_number else 1
			end_column := d.range.end_column if d.range.end_line_number == line_number else max_column
			// Relax the check around `show_if_collapsed` decorations to also include +/- 1 character
			slack := 1 if d.options.show_if_collapsed else 0
			if start_column > anchor.range.start_column + slack || anchor.range.end_column - slack > end_column do continue
		}
		decorations[count] = d
		count += 1
	}
	return decorations[:count]
}

@(private)
content_hover_compute_async :: proc(editor: ^eb.Code_Editor, participants: []^Editor_Hover_Participant, options: Content_Hover_Computer_Options, stream: ^Hover_Stream) {
	if !eb.code_editor_has_model(editor) do return
	decorations := get_line_decorations(editor, options.anchor)
	for p in participants {
		if p.compute_async == nil do continue
		stream.pending += 1
		p.compute_async(p, options.anchor, decorations, options.source, stream.token_source.token, stream)
	}
}

// Appends with one reference each.
@(private)
content_hover_compute_sync :: proc(editor: ^eb.Code_Editor, participants: []^Editor_Hover_Participant, options: Content_Hover_Computer_Options, result: ^[dynamic]^Hover_Part) {
	if !eb.code_editor_has_model(editor) do return
	decorations := get_line_decorations(editor, options.anchor)
	for p in participants do if p.compute_sync != nil do p.compute_sync(p, options.anchor, decorations, options.source, result)
}

// Ported from pierre/packages/diffs/src/{rows/markRow.ts,rows/LineCuts.ts,utils/hast_utils.ts} (Apache-2.0)
// Walks the text of a Line_Cell in pieces that look the same: split at token edges and at the edges of the word diff marks,
// up to the cut. Building a line:
//
//	c := row_text_begin(&cell)
//	for piece in row_text_next(&c) {
//		if piece.mark_start do ... // open <span data-diff-span="">
//		... // the text, in <span class=token_class_name(piece.type)> unless the type is .None
//		if piece.mark_end do ... // close it
//	}
package diffs

import "hc:highlights"

Row_Text_Cursor :: struct {
	cell:       ^Line_Cell,
	at, end:    int,
	run, mark:  int,
}

Row_Text_Piece :: struct {
	text:       string16, // part of the cell's text, never empty
	start:      int, // UTF-16 offset in the line
	type:       highlights.Token_Type,
	marked:     bool, // inside a word diff mark
	mark_start: bool, // the first piece of its mark
	mark_end:   bool, // the last one
	token_start, token_end: int, // the whole token, for token events; the plain stretch when it has no type
}

row_text_begin :: proc(cell: ^Line_Cell) -> Row_Text_Cursor {
	end := len(cell.text)
	if cell.cut_length >= 0 do end = min(end, cell.cut_length)
	return {cell = cell, end = end}
}

row_text_next :: proc(c: ^Row_Text_Cursor) -> (piece: Row_Text_Piece, ok: bool) {
	if c.at >= c.end do return
	runs, marks := c.cell.runs, c.cell.marks
	for c.run < len(runs) && int(runs[c.run].end) <= c.at do c.run += 1
	for c.mark < len(marks) && marks[c.mark].end <= c.at do c.mark += 1

	piece.start = c.at
	piece.token_start = int(runs[c.run - 1].end) if c.run > 0 else 0
	piece.token_end = len(c.cell.text)
	if c.run < len(runs) {
		piece.type = runs[c.run].type
		piece.token_end = min(piece.token_end, int(runs[c.run].end))
	}
	end := min(c.end, piece.token_end)
	if c.mark < len(marks) {
		mark := marks[c.mark]
		if mark.start <= c.at {
			end = min(end, mark.end)
			piece.marked = true
			piece.mark_start = mark.start == c.at
			piece.mark_end = end == mark.end || end == c.end
		} else {
			end = min(end, mark.start)
		}
	}
	piece.text = c.cell.text[c.at:end]
	c.at = end
	return piece, true
}

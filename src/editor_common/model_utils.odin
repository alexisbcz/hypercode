// Ported from vscode/src/vs/editor/common/model/utils.ts (MIT)
package editor_common

// The visible indentation of the line, or -1 if it consists only of whitespace.
compute_indent_level :: proc "contextless" (line: string16, tab_size: int) -> int {
	indent := 0
	for c in transmute([]u16)line {
		if c == ' ' do indent += 1
		else if c == '\t' do indent = indent - indent % tab_size + tab_size
		else do return indent
	}
	return -1 // line only consists of whitespace
}

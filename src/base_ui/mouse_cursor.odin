// Ported from vscode/src/vs/base/browser/ui/mouseCursor/mouseCursor.ts and mouseCursor.css (MIT)
package base_ui

MOUSE_CURSOR_TEXT_CSS_CLASS_NAME :: "monaco-mouse-cursor-text"

MOUSE_CURSOR_CSS :: `
.monaco-mouse-cursor-text {
	cursor: text;
}
`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("mouseCursor", MOUSE_CURSOR_CSS)}

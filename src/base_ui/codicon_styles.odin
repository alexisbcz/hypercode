// Ported from vscode/src/vs/base/browser/ui/codicons/codicon/codicon.css and codicon-modifiers.css (MIT)
// The rules of the single icons come from platform.icons_style_sheet_get_css.
package base_ui

import "hc:dom"

CODICON_CSS :: `
.codicon[class*='codicon-'] {
	font: normal normal normal 16px/1 codicon;
	display: inline-block;
	text-decoration: none;
	text-align: center;
	text-transform: none;
	user-select: none;
	-webkit-user-select: none;
}

.codicon-wrench-subaction {
	opacity: 0.5;
}

@keyframes codicon-spin {
	100% {
		transform:rotate(360deg);
	}
}

.codicon-sync.codicon-modifier-spin,
.codicon-loading.codicon-modifier-spin,
.codicon-gear.codicon-modifier-spin,
.codicon-notebook-state-executing.codicon-modifier-spin,
.codicon-loading,
.codicon-tree-item-loading::before {
	/* Use steps to throttle FPS to reduce CPU usage */
	animation: codicon-spin 1.5s steps(30) infinite;
	/* Ensure rotation happens around exact center to prevent wobble */
	transform-origin: center center;
}

.codicon-modifier-disabled {
	opacity: 0.4;
}
`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("codicon", CODICON_CSS)}

// Replaces the @font-face rule: `ttf` is the content of codicon.ttf. Call it once for each document.
register_codicon_font :: proc(doc: ^dom.Document, ttf: []u8) -> bool {
	return dom.register_font(doc, "codicon", ttf)
}

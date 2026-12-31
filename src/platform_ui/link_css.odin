// Ported from vscode/src/vs/platform/opener/browser/link.css (MIT)
package platform_ui

import "hc:base_ui"

// The prefix puts the rules behind those of the widgets in base_ui.
@(init, private = "file")
register :: proc "contextless" () {base_ui.register_widget_css("~platform-link", LINK_CSS)}

@(private = "file")
LINK_CSS :: `
.monaco-link {
	color: var(--vscode-textLink-foreground);
}
.monaco-link:hover {
	color: var(--vscode-textLink-activeForeground);
}
`

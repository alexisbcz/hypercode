// Ported from vscode/src/vs/base/browser/ui/severityIcon/{severityIcon.ts,media/severityIcon.css} (MIT)
package base_ui

import "hc:base"

SEVERITY_ICON_CSS :: `
.monaco-editor .zone-widget .codicon.codicon-error,
.markers-panel .marker-icon.error, .markers-panel .marker-icon .codicon.codicon-error,
.text-search-provider-messages .providerMessage .codicon.codicon-error,
.extensions-viewlet > .extensions .codicon.codicon-error,
.extension-editor .codicon.codicon-error,
.chat-attached-context-attachment .codicon.codicon-error {
	color: var(--vscode-problemsErrorIcon-foreground);
}

.monaco-editor .zone-widget .codicon.codicon-warning,
.markers-panel .marker-icon.warning, .markers-panel .marker-icon .codicon.codicon-warning,
.text-search-provider-messages .providerMessage .codicon.codicon-warning,
.extensions-viewlet > .extensions .codicon.codicon-warning,
.extension-editor .codicon.codicon-warning,
.preferences-editor .codicon.codicon-warning {
	color: var(--vscode-problemsWarningIcon-foreground);
}

.monaco-editor .zone-widget .codicon.codicon-info,
.markers-panel .marker-icon.info, .markers-panel .marker-icon .codicon.codicon-info,
.text-search-provider-messages .providerMessage .codicon.codicon-info,
.extensions-viewlet > .extensions .codicon.codicon-info,
.extension-editor .codicon.codicon-info {
	color: var(--vscode-problemsInfoIcon-foreground);
}
`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("severityIcon", SEVERITY_ICON_CSS)}

// The CSS classes of the icon for a severity.
severity_icon_class_name :: proc(severity: base.Severity) -> string {
	switch severity {
	case .Ignore: return "severity-ignore codicon codicon-" + base.CODICON_INFO.id
	case .Info: return "codicon codicon-" + base.CODICON_INFO.id
	case .Warning: return "codicon codicon-" + base.CODICON_WARNING.id
	case .Error: return "codicon codicon-" + base.CODICON_ERROR.id
	}
	return ""
}

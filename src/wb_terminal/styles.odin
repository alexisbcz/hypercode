// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/terminal/browser/media/terminal.css (MIT)
package wb_terminal

import "base:runtime"
import "hc:base_ui"

@(init, private = "file")
register_styles :: proc "contextless" () {
	context = runtime.default_context()
	base_ui.register_widget_css("~workbench-terminal", CSS)
}

@(private = "file")
CSS :: `
.integrated-terminal { position: relative; width: 100%; height: 100%; display: flex; flex-direction: row; overflow: hidden; }
.integrated-terminal.tabs-left { flex-direction: row-reverse; }
.integrated-terminal .terminal-groups { position: relative; height: 100%; flex: 0 0 auto; overflow: hidden; background-color: var(--vscode-terminal-background, var(--vscode-panel-background)); }
.integrated-terminal .terminal-group { width: 100%; height: 100%; }
.terminal-wrapper { position: relative; width: 100%; height: 100%; overflow: hidden; box-sizing: border-box; }
.terminal-wrapper.fixed-dims { overflow: auto; }
.terminal-wrapper > .terminal-host { position: relative; width: 100%; height: 100%; }
.terminal-group .terminal-wrapper.split-pane:not(.active) { opacity: var(--terminal-inactive-pane-opacity, 0.85); }
.terminal-editor { position: relative; width: 100%; height: 100%; overflow: hidden; background-color: var(--vscode-terminal-background, var(--vscode-editor-background)); }
.terminal-tabs-container { position: relative; height: 100%; flex: 0 0 auto; box-sizing: border-box; overflow: hidden; border-left: 1px solid var(--vscode-terminal-border, var(--vscode-surface-border, transparent)); }
.tabs-left > .terminal-tabs-container { border-left: none; border-right: 1px solid var(--vscode-terminal-border, var(--vscode-surface-border, transparent)); }
.terminal-tabs-list { width: 100%; height: 100%; overflow-x: hidden; overflow-y: auto; outline: none; }
.terminal-tabs-entry { position: relative; display: flex; align-items: center; height: 22px; line-height: 22px; padding: 0 8px 0 9px; box-sizing: border-box; cursor: pointer; white-space: nowrap; overflow: hidden; color: var(--vscode-foreground); }
.terminal-tabs-entry.is-active::before { content: ""; position: absolute; left: 0; top: 0; bottom: 0; width: 1px; background-color: var(--vscode-terminal-tab-activeBorder, var(--vscode-tab-activeBorder)); }
.terminal-tabs-entry:hover { background-color: var(--vscode-list-hoverBackground); color: var(--vscode-list-hoverForeground, var(--vscode-foreground)); }
.terminal-tabs-entry.selected { background-color: var(--vscode-list-inactiveSelectionBackground); color: var(--vscode-list-inactiveSelectionForeground, var(--vscode-foreground)); }
.terminal-tabs-list.has-focus .terminal-tabs-entry.selected { background-color: var(--vscode-list-activeSelectionBackground); color: var(--vscode-list-activeSelectionForeground); }
.terminal-tabs-list.has-focus .terminal-tabs-entry.focused { outline: 1px solid var(--vscode-list-focusOutline); outline-offset: -1px; }
.terminal-tabs-entry .tab-prefix { flex: 0 0 auto; margin-right: 4px; opacity: 0.7; }
.terminal-tabs-entry .tab-icon { flex: 0 0 auto; width: 16px; font-size: 16px; line-height: 22px; margin-right: 6px; }
.terminal-tabs-entry .tab-name { flex: 0 1 auto; overflow: hidden; text-overflow: ellipsis; }
.terminal-tabs-entry .tab-description { flex: 1 1 0; min-width: 0; overflow: hidden; text-overflow: ellipsis; margin-left: 6px; font-size: 0.9em; opacity: 0.7; }
.terminal-tabs-entry .tab-status { flex: 0 0 auto; width: 16px; font-size: 14px; line-height: 22px; margin-left: 4px; }
.terminal-tabs-entry .tab-status.error { color: var(--vscode-problemsErrorIcon-foreground); }
.terminal-tabs-entry .tab-status.warning { color: var(--vscode-problemsWarningIcon-foreground); }
.terminal-tabs-entry .tab-actions { flex: 0 0 auto; display: none; align-items: center; margin-left: 4px; }
.terminal-tabs-entry:hover .tab-actions, .terminal-tabs-list.has-focus .terminal-tabs-entry.focused .tab-actions { display: flex; }
.terminal-tabs-entry .tab-action { width: 20px; height: 20px; line-height: 20px; font-size: 16px; text-align: center; border-radius: 5px; }
.terminal-tabs-entry .tab-action:hover { background-color: var(--vscode-toolbar-hoverBackground); }
.terminal-tabs-entry.drop-into { background-color: var(--vscode-list-dropBackground); }
.terminal-tabs-entry.drop-before { box-shadow: inset 0 2px 0 var(--vscode-focusBorder); }
.terminal-tabs-entry.drop-after { box-shadow: inset 0 -2px 0 var(--vscode-focusBorder); }
.terminal-tabs-entry .tab-rename { position: absolute; left: 30px; right: 4px; top: 1px; height: 20px; box-sizing: border-box; padding: 0 4px; border: 1px solid var(--vscode-inputOption-activeBorder, var(--vscode-focusBorder)); background-color: var(--vscode-input-background); color: var(--vscode-input-foreground); font: inherit; outline: none; }
`

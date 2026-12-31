// Written for Hypercode; the look follows vscode/src/vs/workbench/contrib/debug/browser/media/*.css and the theming participants of
// {breakpointEditorContribution,debugColors,statusbarColorProvider}.ts (MIT).
package wb_debug

import "hc:base_ui"

@(init, private = "file")
register_css :: proc "contextless" () {base_ui.register_widget_css("~debug", CSS)}

@(private = "file")
CSS :: `
/* ---- Views */
.monaco-workbench .debug-pane { position: relative; height: 100%; }
.monaco-workbench .debug-tree-edit { position: absolute; z-index: 5; height: 22px; box-sizing: border-box; display: flex; align-items: center; background-color: var(--vscode-sideBar-background); }
.monaco-workbench .debug-tree-edit > * { width: 100%; }
.monaco-workbench .debug-tree-edit .monaco-inputbox { font-family: var(--monaco-monospace-font); font-size: 11px; }
.monaco-workbench .debug-tree-edit .monaco-inputbox > .ibwrapper > .input { padding: 0 4px; height: 20px; }
.monaco-workbench .monaco-action-bar .actions-container > .action-item.start-debug-action-item { display: flex; align-items: center; min-width: 0; flex-shrink: 1; overflow: hidden; line-height: 20px; border-radius: 5px; }
.monaco-workbench .start-debug-action-item .codicon-debug-start { flex-shrink: 0; width: 18px; height: 22px; line-height: 22px; padding: 0 1px 0 2px; margin-left: 1px; text-align: center; cursor: pointer; color: var(--vscode-debugIcon-startForeground) !important; }
.monaco-workbench .start-debug-action-item .configuration { min-width: 0; overflow: hidden; }
.monaco-workbench .start-debug-action-item .monaco-select-box { max-width: 220px; height: 22px; padding: 0 24px 0 8px; font-size: 12px; text-overflow: ellipsis; white-space: nowrap; }

/* ---- Expressions, also in the console and in hovers */
.monaco-workbench .repl .expression, .monaco-workbench .debug-hover-widget .expression { font-family: var(--monaco-monospace-font); white-space: pre; }
.monaco-workbench .expression .name { color: var(--vscode-debugTokenExpression-name); }
.monaco-workbench .expression .type { color: var(--vscode-debugTokenExpression-type); }
.monaco-workbench .expression .value { color: var(--vscode-debugTokenExpression-value); }
.monaco-workbench .expression .name + .value, .monaco-workbench .expression .type + .value { margin-left: 6px; }
.monaco-workbench .expression .value.unavailable { font-style: italic; }
.monaco-workbench .expression .value.error { color: var(--vscode-debugTokenExpression-error); }
.monaco-workbench .expression .value.boolean { color: var(--vscode-debugTokenExpression-boolean); }
.monaco-workbench .expression .value.number { color: var(--vscode-debugTokenExpression-number); }
.monaco-workbench .expression .value.string { color: var(--vscode-debugTokenExpression-string); }
.monaco-workbench .expression .name.virtual, .monaco-workbench .expression .name.internal { opacity: 0.5; }

/* ---- Icons */
.monaco-workbench :is(.part > .title > .title-actions, .debug-toolbar, .debug-pane) .codicon-debug-start { color: var(--vscode-debugIcon-startForeground) !important; }
.monaco-workbench :is(.part > .title > .title-actions, .debug-toolbar, .debug-pane) .codicon-debug-pause { color: var(--vscode-debugIcon-pauseForeground) !important; }
.monaco-workbench :is(.part > .title > .title-actions, .debug-toolbar, .debug-pane) .codicon-debug-stop { color: var(--vscode-debugIcon-stopForeground) !important; }
.monaco-workbench :is(.part > .title > .title-actions, .debug-toolbar, .debug-pane) .codicon-debug-disconnect { color: var(--vscode-debugIcon-disconnectForeground) !important; }
.monaco-workbench :is(.part > .title > .title-actions, .debug-toolbar, .debug-pane) :is(.codicon-debug-restart, .codicon-debug-restart-frame) { color: var(--vscode-debugIcon-restartForeground) !important; }
.monaco-workbench :is(.part > .title > .title-actions, .debug-toolbar, .debug-pane) .codicon-debug-step-over { color: var(--vscode-debugIcon-stepOverForeground) !important; }
.monaco-workbench :is(.part > .title > .title-actions, .debug-toolbar, .debug-pane) .codicon-debug-step-into { color: var(--vscode-debugIcon-stepIntoForeground) !important; }
.monaco-workbench :is(.part > .title > .title-actions, .debug-toolbar, .debug-pane) .codicon-debug-step-out { color: var(--vscode-debugIcon-stepOutForeground) !important; }
.monaco-workbench :is(.part > .title > .title-actions, .debug-toolbar, .debug-pane) :is(.codicon-debug-continue, .codicon-debug-reverse-continue) { color: var(--vscode-debugIcon-continueForeground) !important; }
.monaco-workbench :is(.part > .title > .title-actions, .debug-toolbar, .debug-pane) .codicon-debug-step-back { color: var(--vscode-debugIcon-stepBackForeground) !important; }

:is(.monaco-editor .glyph-margin-widgets, .monaco-workbench .disassembly-view, .monaco-editor .contentWidgets) {
	:is(.codicon-debug-breakpoint, .codicon-debug-breakpoint-conditional, .codicon-debug-breakpoint-log, .codicon-debug-breakpoint-function, .codicon-debug-breakpoint-data, .codicon-debug-breakpoint-unsupported),
	.codicon-debug-hint:not([class*='codicon-debug-breakpoint']):not([class*='codicon-debug-stackframe']) { color: var(--vscode-debugIcon-breakpointForeground) !important; }
	.codicon-debug-breakpoint-pending { color: var(--vscode-debugIcon-breakpointForeground) !important; font-size: 12px !important; }
	:is(.codicon-debug-breakpoint-disabled, .codicon-debug-breakpoint-conditional-disabled, .codicon-debug-breakpoint-log-disabled, .codicon-debug-breakpoint-function-disabled, .codicon-debug-breakpoint-data-disabled) { color: var(--vscode-debugIcon-breakpointDisabledForeground); }
	:is(.codicon-debug-breakpoint-unverified, .codicon-debug-breakpoint-conditional-unverified, .codicon-debug-breakpoint-log-unverified, .codicon-debug-breakpoint-function-unverified, .codicon-debug-breakpoint-data-unverified) { color: var(--vscode-debugIcon-breakpointUnverifiedForeground); }
	.codicon-debug-stackframe { color: var(--vscode-debugIcon-breakpointCurrentStackframeForeground) !important; }
	.codicon-debug-stackframe-focused { color: var(--vscode-debugIcon-breakpointStackframeForeground) !important; }
}
.codicon-debug-breakpoint.codicon-debug-stackframe-focused::after, .codicon-debug-breakpoint.codicon-debug-stackframe::after,
.codicon-debug-breakpoint-conditional.codicon-debug-stackframe-focused::after, .codicon-debug-breakpoint-conditional.codicon-debug-stackframe::after {
	content: "\eb8a"; font-family: codicon; position: absolute; color: var(--vscode-debugIcon-breakpointForeground) !important;
}
.codicon-debug-hint { cursor: pointer; }
.codicon-debug-hint:not([class*='codicon-debug-breakpoint']):not([class*='codicon-debug-stackframe']) { opacity: 0.4 !important; }

/* ---- Editor */
.inline-breakpoint-widget.codicon { display: flex !important; align-items: center; }
.inline-breakpoint-widget.codicon-debug-breakpoint-disabled { opacity: 0.7; }
.monaco-editor .inline-breakpoint-widget { cursor: pointer; }
.monaco-editor .inline-breakpoint-widget.line-start { left: -8px !important; }
.monaco-editor .debug-breakpoint-placeholder { width: 0.9em; display: inline-flex; vertical-align: middle; margin-top: -1px; }
.monaco-editor .view-overlays .debug-top-stack-frame-line { background-color: var(--vscode-editor-stackFrameHighlightBackground); }
.monaco-editor .view-overlays .debug-focused-stack-frame-line { background-color: var(--vscode-editor-focusedStackFrameHighlightBackground); }
.monaco-editor .debug-top-stack-frame-column { font: normal normal normal 16px/1 codicon; margin-left: 0; margin-right: 4px; margin-top: -1px; align-items: center; width: 0.9em; display: inline-flex; vertical-align: middle; color: var(--vscode-debugIcon-breakpointCurrentStackframeForeground) !important; }
.monaco-editor .debug-top-stack-frame-column.start-of-line { position: absolute; top: 50%; transform: translate(-17px, -50%); margin-top: 0; }
.monaco-editor .debug-inline-value { background-color: var(--vscode-editor-inlineValuesBackground); color: var(--vscode-editor-inlineValuesForeground); }

.monaco-editor .zone-widget .zone-widget-container.breakpoint-widget { display: flex; border-color: #007ACC; background: var(--vscode-editor-background); }
.breakpoint-widget .breakpoint-select-container { display: flex; justify-content: center; flex-direction: column; padding: 0 10px; flex-shrink: 0; }
.breakpoint-widget .monaco-select-box { min-width: 100px; min-height: 18px; padding: 2px 20px 2px 8px; }
.breakpoint-widget .breakpoint-input-container { flex: 1; min-width: 0; display: flex; align-items: center; }
.breakpoint-widget .breakpoint-input-container > .debug-code-input { flex: 1; min-width: 0; }
.breakpoint-widget .select-breakpoint-container { display: flex; align-items: center; gap: 10px; flex-grow: 1; width: 0; }
.breakpoint-widget .select-breakpoint-container .monaco-button { padding: 4px 8px; line-height: 14px; flex-grow: 0; width: initial; }
.breakpoint-widget .select-box-container { width: 300px; }
.breakpoint-widget .select-mode-container { display: flex; justify-content: center; flex-direction: column; }
.breakpoint-widget .select-mode-container .select-box-container { width: 100px; margin-right: 10px; }

.monaco-editor .zone-widget.exception-widget-container { overflow: hidden; }
.monaco-editor .zone-widget .zone-widget-container.exception-widget { padding-bottom: 6px; white-space: pre-wrap; user-select: text; background-color: var(--vscode-editor-background); font-size: 11px; }
.exception-widget .title { display: flex; align-items: center; gap: 4px; padding: 2px 2px 2px 10px; font-size: 13px; background-color: var(--vscode-debugExceptionWidget-background); border-bottom: 1px solid var(--vscode-debugExceptionWidget-border); }
.exception-widget .title .codicon-error { color: var(--vscode-editorError-foreground); }
.exception-widget .title .label { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.exception-widget .title .actions { flex: none; display: flex; }
.exception-widget .title .exception-action { width: 20px; height: 20px; display: flex; align-items: center; justify-content: center; border-radius: 5px; cursor: pointer; }
.exception-widget .title .exception-action:hover { background-color: var(--vscode-toolbar-hoverBackground); }
.exception-widget .description, .exception-widget .stack-trace { font-family: var(--monaco-monospace-font); padding: 0 10px; margin-top: 0.5em; }
.exception-widget .stack-trace { overflow: auto; }
.debug-link { cursor: pointer; }
.debug-link:hover { text-decoration: underline; }
.exception-widget .stack-trace .debug-link { text-decoration: underline; }

.monaco-editor .debug-hover-widget { position: absolute; z-index: 50; user-select: text; word-break: break-all; white-space: pre; border: 1px solid var(--vscode-editorHoverWidget-border); border-radius: 8px; overflow: hidden; background-color: var(--vscode-editorHoverWidget-background); color: var(--vscode-editorHoverWidget-foreground); box-shadow: var(--vscode-shadow-lg, 0 2px 8px var(--vscode-widget-shadow)); }
.debug-hover-widget .complex-value { width: 420px; max-width: 550px; }
.debug-hover-widget .complex-value .title, .debug-hover-widget .complex-value .tip { padding: 0 2px 0 15px; font-size: 11px; line-height: 18px; height: 18px; word-break: normal; text-overflow: ellipsis; overflow: hidden; white-space: pre; }
.debug-hover-widget .complex-value .title { border-bottom: 1px solid rgba(128, 128, 128, 0.35); }
.debug-hover-widget .complex-value .tip { border-top: 1px solid rgba(128, 128, 128, 0.35); opacity: 0.5; }
.debug-hover-widget .debug-hover-tree { position: relative; line-height: 18px; cursor: pointer; }
.debug-hover-widget .simple-value { max-width: 550px; max-height: 500px; overflow: auto; padding: 4px 5px; font-family: var(--monaco-monospace-font); white-space: pre-wrap; }

/* ---- Toolbar and status bar */
.monaco-workbench .debug-toolbar { position: absolute; z-index: 2520; height: 28px; display: flex; align-items: center; padding-left: 2px; left: 0; top: 0; box-sizing: border-box; border: 1px solid var(--vscode-debugToolBar-border, transparent); border-radius: 8px; background-color: var(--vscode-debugToolBar-background); box-shadow: var(--vscode-shadow-lg, 0 2px 8px var(--vscode-widget-shadow)); }
.debug-toolbar .monaco-action-bar .action-item { margin-right: 4px; }
.debug-toolbar .monaco-action-bar .action-item .action-label { margin-right: 0; display: flex; align-items: center; justify-content: center; }
.debug-toolbar .focus-session-action-item .monaco-select-box { max-width: 220px; height: 22px; padding: 0 24px 0 8px; text-overflow: ellipsis; white-space: nowrap; }
.debug-toolbar .drag-area { cursor: grab; width: 20px; height: 100%; opacity: 0.5; display: flex; align-items: center; justify-content: center; }
.debug-toolbar .drag-area.dragged { cursor: grabbing; }
.monaco-workbench .part.statusbar.debugging { background-color: var(--vscode-statusBar-debuggingBackground); color: var(--vscode-statusBar-debuggingForeground); }
.monaco-workbench .part.statusbar.debugging .statusbar-item > .statusbar-item-label { color: inherit; }
.monaco-workbench .part.statusbar.debugging::after { background-color: var(--vscode-statusBar-debuggingBorder) !important; }

/* ---- Console */
.monaco-workbench .repl { height: 100%; box-sizing: border-box; overflow: hidden; display: flex; flex-direction: column; }
.repl .repl-filter { flex: none; height: 32px; box-sizing: border-box; display: flex; align-items: center; gap: 6px; padding: 4px 10px; }
.repl .repl-session { flex: none; max-width: 200px; display: flex; align-items: center; gap: 2px; padding: 0 4px; height: 22px; border-radius: 4px; cursor: pointer; }
.repl .repl-session:empty { display: none; }
.repl .repl-session:hover, .repl .repl-filter-presets:hover { background-color: var(--vscode-toolbar-hoverBackground); }
.repl .repl-session-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.repl .repl-filter-input { flex: 1; min-width: 60px; max-width: 420px; }
.repl .repl-filter-count { flex: none; padding: 1px 6px; border-radius: 10px; font-size: 11px; background-color: var(--vscode-badge-background); color: var(--vscode-badge-foreground); }
.repl .repl-filter-count:empty { display: none; }
.repl .repl-filter-presets { flex: none; width: 22px; height: 22px; display: flex; align-items: center; justify-content: center; border-radius: 5px; cursor: pointer; }
.repl .repl-tree { flex: none; overflow: hidden; }
.repl .repl-row { display: flex; align-items: flex-start; box-sizing: border-box; padding-right: 8px; user-select: text; white-space: pre; font-family: var(--vscode-repl-font-family); font-size: var(--vscode-repl-font-size); line-height: var(--vscode-repl-line-height); }
.repl .repl-twistie { flex: none; width: 16px; height: var(--vscode-repl-line-height); display: flex; align-items: center; justify-content: center; user-select: none; }
.repl .repl-content { flex: 1 1 auto; min-width: 0; overflow: hidden; }
.repl .repl-content.group { font-weight: 600; cursor: pointer; }
.repl .word-wrap .repl-content { white-space: pre-wrap; overflow-wrap: break-word; word-break: break-all; }
.repl .repl-content.warn { color: var(--vscode-debugConsole-warningForeground); }
.repl .repl-content.error { color: var(--vscode-debugConsole-errorForeground); }
.repl .repl-content.info { color: var(--vscode-debugConsole-infoForeground); }
.repl .repl-content.ignore { font-style: italic; }
.repl .repl-row:has(.input) .repl-twistie { color: var(--vscode-debugConsoleInputIcon-foreground); }
.repl .repl-count { flex: none; min-width: 16px; height: 16px; line-height: 16px; margin: 1px 4px 0 0; padding: 0 5px; box-sizing: border-box; border-radius: 8px; font-size: 11px; text-align: center; background-color: var(--vscode-badge-background); color: var(--vscode-badge-foreground); }
.repl .repl-source { flex: 0 1 auto; max-width: 400px; margin-left: 12px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; text-align: right; text-decoration: underline; cursor: pointer; user-select: none; color: var(--vscode-debugConsole-sourceForeground); }
.repl .repl-input-wrapper { flex: none; display: flex; align-items: flex-start; box-sizing: border-box; padding-top: 3px; border-top: 1px solid var(--vscode-panelInput-border, var(--vscode-panel-border)); }
.repl .repl-input-wrapper.inactive { opacity: 0.6; }
.repl .repl-input-chevron { flex: none; width: 16px; padding: 0 6px 0 8px; display: flex; justify-content: center; font-weight: 600; color: var(--vscode-debugConsoleInputIcon-foreground); }
.repl .debug-code-input { flex: 1; min-width: 0; }

.repl .code-bold { font-weight: bold; }
.repl .code-italic { font-style: italic; }
.repl .code-underline { text-decoration: underline; }
.repl .code-double-underline { text-decoration: underline double; }
.repl .code-strike-through { text-decoration: line-through; }
.repl .code-overline { text-decoration: overline; }
.repl .code-overline.code-underline.code-strike-through { text-decoration: overline underline line-through; }
.repl .code-overline.code-underline { text-decoration: overline underline; }
.repl .code-overline.code-strike-through { text-decoration: overline line-through; }
.repl .code-underline.code-strike-through { text-decoration: underline line-through; }
.repl .code-double-underline.code-strike-through { text-decoration: underline line-through double; }
.repl .code-dim { opacity: 0.4; }
.repl .code-hidden { opacity: 0; }
.repl .code-blink { animation: code-blink-key 1s cubic-bezier(1, 0, 0, 1) infinite alternate; }
.repl .code-rapid-blink { animation: code-blink-key 0.3s cubic-bezier(1, 0, 0, 1) infinite alternate; }
@keyframes code-blink-key { to { opacity: 0.4; } }
.repl .code-subscript { vertical-align: sub; font-size: smaller; line-height: normal; }
.repl .code-superscript { vertical-align: super; font-size: smaller; line-height: normal; }

/* ---- Disassembly and memory */
.monaco-workbench :is(.disassembly-view, .memory-view) { position: relative; overflow: hidden; outline: none; font-family: var(--monaco-monospace-font); background-color: var(--vscode-editor-background); color: var(--vscode-editor-foreground); }
:is(.disassembly-header, .memory-header) { height: 24px; line-height: 24px; box-sizing: border-box; display: flex; font-size: 11px; white-space: pre; overflow: hidden; opacity: 0.8; border-bottom: 1px solid var(--vscode-editorGroup-border); }
:is(.disassembly-scroller, .memory-scroller) { position: relative; overflow: auto; }
:is(.disassembly-content, .memory-content) { position: relative; min-width: 100%; }
:is(.disassembly-message, .memory-message) { position: absolute; top: 24px; left: 0; right: 0; padding: 16px; font-family: var(--monaco-font); opacity: 0.8; }
:is(.disassembly-message, .memory-message):empty { display: none; }
.disassembly-row { position: absolute; left: 0; right: 0; white-space: pre; }
.disassembly-row.focused { background-color: var(--vscode-list-inactiveSelectionBackground); }
.disassembly-view:focus-within .disassembly-row.focused { outline: 1px solid var(--vscode-focusBorder); outline-offset: -1px; }
.disassembly-row.invalid .disassembly-code { opacity: 0.5; }
.disassembly-source { padding-left: 22px; color: var(--vscode-editorLineNumber-activeForeground); overflow: hidden; text-overflow: ellipsis; }
.disassembly-code { display: flex; }
.disassembly-code.debug-top-stack-frame-line { background-color: var(--vscode-editor-stackFrameHighlightBackground); }
.disassembly-code.debug-focused-stack-frame-line { background-color: var(--vscode-editor-focusedStackFrameHighlightBackground); }
.disassembly-breakpoint { position: relative; flex: none; width: 22px; cursor: pointer; }
.disassembly-breakpoint > * { position: absolute; left: 3px; top: 0; bottom: 0; display: flex; align-items: center; }
.disassembly-breakpoint > .codicon-debug-hint { visibility: hidden; }
.disassembly-breakpoint:hover > .codicon-debug-hint { visibility: visible; }
.disassembly-address { flex: none; width: 22ch; color: var(--vscode-editorLineNumber-foreground); }
.disassembly-bytes { flex: none; width: 34ch; padding-right: 2ch; box-sizing: border-box; overflow: hidden; text-overflow: ellipsis; opacity: 0.7; }
.disassembly-instruction { flex: 1; min-width: 0; }
.disassembly-symbol { opacity: 0.7; }
.disassembly-header { padding-left: 22px; }
.memory-view.ended .memory-content { opacity: 0.6; }
.memory-row { position: absolute; left: 0; right: 0; height: 20px; line-height: 20px; display: flex; white-space: pre; }
.memory-address { flex: none; width: 18ch; padding-left: 10px; color: var(--vscode-editorLineNumber-foreground); }
.memory-bytes { flex: none; width: 50ch; }
.memory-byte { display: inline-block; width: 3ch; text-align: center; box-sizing: border-box; }
.memory-byte:nth-child(8) { width: 4ch; padding-right: 1ch; }
.memory-text { flex: none; padding-left: 2ch; }
.memory-character { display: inline-block; width: 1ch; }
.memory-character.unprintable { opacity: 0.4; }
:is(.memory-byte, .memory-character).changed { color: var(--vscode-editorGutter-modifiedBackground); }
:is(.memory-byte, .memory-character).selected { background-color: var(--vscode-editor-selectionBackground); }
`

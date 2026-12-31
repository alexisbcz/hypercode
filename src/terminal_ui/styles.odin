// Ported from vscode/src/vs/workbench/contrib/terminal/browser/media/terminal.css, terminalContrib/stickyScroll/browser/media/stickyScroll.css and codeEditor/browser/find/simpleFindWidget.css (MIT)
// The stylesheet. Windows that are registered with base_ui.register_window have it. The colours are set by colors_apply.
package terminal_ui

import "hc:base_ui"

@(init, private = "file")
register_css :: proc "contextless" () {base_ui.register_widget_css("terminal-view", CSS)}

@(private = "file")
CSS :: `
.terminal-view {
	position: relative;
	width: 100%;
	height: 100%;
	overflow: hidden;
	background-color: var(--terminal-background);
	color: var(--terminal-foreground);
	user-select: none;
}
.terminal-screen {
	position: absolute;
	left: 0;
	top: 0;
	bottom: 0;
	right: 14px;
	outline: none;
	overflow: hidden;
	cursor: text;
}
.monaco-workbench .terminal-view .terminal-screen:focus {
	outline: none;
}
.monaco-workbench.hc-black .terminal-view .terminal-screen:focus::before,
.monaco-workbench.hc-light .terminal-view .terminal-screen:focus::before {
	content: "";
	position: absolute;
	left: 0;
	top: 0;
	right: 0;
	bottom: 0;
	z-index: 32;
	pointer-events: none;
	border: 1px solid var(--terminal-contrast-border);
}
.terminal-grid {
	position: absolute;
	pointer-events: none;
}
.terminal-link-target {
	position: absolute;
}
.terminal-flash {
	position: absolute;
	left: 0;
	top: 0;
	right: 0;
	bottom: 0;
	z-index: 34;
	pointer-events: none;
	opacity: 0;
	background-color: var(--terminal-foreground);
	transition: opacity 80ms linear;
}
.terminal-flash.on {
	opacity: 0.15;
}
.terminal-view.drop::after {
	content: "";
	position: absolute;
	left: 0;
	top: 0;
	right: 0;
	bottom: 0;
	z-index: 34;
	pointer-events: none;
	background-color: var(--terminal-drop-background);
}

.terminal-gutter {
	position: absolute;
	left: 0;
	top: 0;
	width: 0;
	height: 0;
	z-index: 31;
}
.terminal-view .terminal-command-decoration {
	position: absolute;
	display: flex;
	align-items: center;
	justify-content: center;
	color: var(--terminal-command-success);
}
.terminal-view .terminal-command-decoration.error {
	color: var(--terminal-command-error);
}
.terminal-view .terminal-command-decoration.default {
	pointer-events: none;
	color: var(--terminal-command-default);
}
.terminal-view .terminal-command-decoration:not(.default):hover {
	cursor: pointer;
}
.terminal-view .terminal-command-decoration:not(.default):hover::before {
	border-radius: 5px;
	background-color: var(--terminal-toolbar-hover);
}
.terminal-scroll-highlight {
	position: absolute;
	box-sizing: border-box;
	width: 5px;
	z-index: 31;
	pointer-events: none;
	background-color: var(--terminal-focus-border);
}
.terminal-scroll-highlight-outline {
	position: absolute;
	box-sizing: border-box;
	z-index: 31;
	pointer-events: none;
	border: 1px solid var(--terminal-focus-border);
}

.terminal-scrollbar {
	position: absolute;
	top: 0;
	right: 0;
	bottom: 0;
	width: 14px;
	z-index: 31;
}
.terminal-scrollbar .terminal-scrollable {
	position: absolute;
	left: 0;
	top: 0;
	width: 100%;
	height: 100%;
}
.terminal-ruler {
	position: absolute;
	left: 0;
	top: 0;
	width: 100%;
	height: 100%;
	pointer-events: none;
}

.terminal-sticky-scroll {
	display: none;
	position: absolute;
	left: 0;
	right: 14px;
	padding-left: 20px;
	overflow: hidden;
	z-index: 32;
	background-color: var(--terminal-sticky-background);
	box-shadow: var(--vscode-scrollbar-shadow) 0 3px 2px -2px;
	border-bottom: 1px solid var(--terminal-sticky-border);
}
.terminal-sticky-scroll.visible {
	display: block;
}
.terminal-sticky-canvas {
	display: block;
	position: relative;
	z-index: 1;
	pointer-events: none;
}
.terminal-sticky-scroll .hover-overlay {
	position: absolute;
	left: 0;
	right: 0;
	top: 0;
	bottom: 0;
	cursor: pointer;
}
.terminal-sticky-scroll .hover-overlay:hover {
	background-color: var(--terminal-sticky-hover);
}

.terminal-view .simple-find-part-wrapper {
	overflow: hidden;
	z-index: 33;
	position: absolute;
	top: 0;
	right: 18px;
	max-width: calc(100% - 64px);
	pointer-events: none;
	padding: 0 10px 10px;
}
.terminal-view .simple-find-part .monaco-inputbox > .ibwrapper > input {
	text-overflow: clip;
}
.terminal-view .simple-find-part {
	visibility: hidden;
	z-index: 10;
	position: relative;
	top: -45px;
	display: flex;
	box-sizing: border-box;
	padding: 4px;
	align-items: center;
	pointer-events: auto;
	transition: top 200ms linear;
	background-color: var(--terminal-widget-background);
	color: var(--terminal-widget-foreground);
	box-shadow: 0 0 8px 2px rgba(0, 0, 0, 0.36);
	border: 1px solid var(--terminal-widget-border);
	border-bottom-left-radius: 4px;
	border-bottom-right-radius: 4px;
	font-size: 12px;
}
@media (prefers-reduced-motion: reduce) {
	.terminal-view .simple-find-part {
		transition: none;
	}
	.terminal-flash {
		transition: none;
	}
}
.terminal-view .simple-find-part.visible {
	visibility: visible;
}
.terminal-view .simple-find-part.visible-transition {
	top: 0;
}
.terminal-view .simple-find-part .monaco-findInput {
	flex: 1;
}
.terminal-view .simple-find-part input::placeholder {
	color: var(--terminal-input-placeholder);
}
.terminal-view .simple-find-part .matchesCount {
	box-sizing: border-box;
	width: 73px;
	max-width: 73px;
	min-width: 73px;
	padding-left: 5px;
}
.terminal-view .simple-find-part.reduced-find-widget .matchesCount {
	display: none;
}
.terminal-view .matchesCount.no-results {
	color: var(--terminal-error-foreground);
}
.terminal-view .simple-find-part .button {
	min-width: 20px;
	width: 20px;
	height: 20px;
	line-height: 20px;
	display: flex;
	flex: initial;
	justify-content: center;
	align-items: center;
	margin-left: 3px;
	border-radius: 5px;
	cursor: pointer;
}
.terminal-view .simple-find-part .button.disabled {
	opacity: 0.3;
	cursor: default;
}
.terminal-view .simple-find-part .button:hover:not(.disabled) {
	background-color: var(--terminal-toolbar-hover);
}
.terminal-view .simple-find-part .button:focus-visible {
	outline: 1px solid var(--terminal-focus-border);
	outline-offset: -1px;
}
.terminal-view .simple-find-part .monaco-sash {
	left: 0 !important;
	border-left: 1px solid var(--terminal-sash-border);
	border-bottom-left-radius: 4px;
}
`

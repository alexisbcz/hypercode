// Ported from vscode/src/vs/platform/actions/browser/menuEntryActionViewItem.css (MIT)
package platform_ui

import "hc:base_ui"

// The prefix puts the rules behind those of the widgets in base_ui.
@(init, private = "file")
register :: proc "contextless" () {base_ui.register_widget_css("~platform-menu-entry-action-view-item", MENU_ENTRY_ACTION_VIEW_ITEM_CSS)}

@(private = "file")
MENU_ENTRY_ACTION_VIEW_ITEM_CSS :: `
.monaco-action-bar .action-item.menu-entry .action-label.icon {
	width: 16px;
	height: 16px;
	background-repeat: no-repeat;
	background-position: 50%;
	background-size: 16px;
}
:where(.menu-entry) .action-label.mask-icon {
	color: var(--vscode-icon-foreground, inherit);
}
.monaco-action-bar .action-item.menu-entry .action-label.icon.mask-icon,
:is(.monaco-dropdown-with-default, .monaco-dropdown-with-primary) > .action-container.menu-entry > .action-label.icon.mask-icon {
	background-image: none;
	position: relative;
}
.monaco-action-bar .action-item.menu-entry .action-label.icon.mask-icon::before,
:is(.monaco-dropdown-with-default, .monaco-dropdown-with-primary) > .action-container.menu-entry > .action-label.icon.mask-icon::before {
	content: '';
	position: absolute;
	inset: 0;
	background-color: currentColor;
	mask-image: var(--menu-entry-icon-mask);
	mask-repeat: no-repeat;
	mask-position: 50%;
	mask-size: 16px;
	-webkit-mask-image: var(--menu-entry-icon-mask);
	-webkit-mask-repeat: no-repeat;
	-webkit-mask-position: 50%;
	-webkit-mask-size: 16px;
	pointer-events: none;
}
.monaco-dropdown-with-primary > .action-container.menu-entry > .action-label.icon.mask-icon {
	width: 16px;
	height: 16px;
}
.monaco-action-bar .action-item.disabled .action-label.icon.mask-icon::before {
	opacity: 1;
}
.monaco-action-bar .action-item.menu-entry.text-only .action-label {
	color: var(--vscode-descriptionForeground);
	overflow: hidden;
	border-radius: 2px;
}
.monaco-action-bar .action-item.menu-entry.text-only.use-comma:not(:last-of-type) .action-label::after {
	content: ', ';
}
.monaco-action-bar .action-item.menu-entry.text-only + .action-item:not(.text-only) > .monaco-dropdown .action-label {
	color: var(--vscode-descriptionForeground);
}
.monaco-dropdown-with-default {
	display: flex !important;
	flex-direction: row;
	border-radius: 5px;
}
.monaco-dropdown-with-default > .action-container > .action-label {
	margin-right: 0;
}
.monaco-dropdown-with-default > .action-container.menu-entry > .action-label.icon {
	width: 16px;
	height: 16px;
	background-repeat: no-repeat;
	background-position: 50%;
	background-size: 16px;
}
.monaco-dropdown-with-default > :is(.action-container, .dropdown-action-container).disabled {
	cursor: default;
}
.monaco-dropdown-with-default > :is(.action-container, .dropdown-action-container).disabled > .action-label {
	opacity: 0.4;
	pointer-events: none;
}
.monaco-dropdown-with-default:hover {
	background-color: var(--vscode-toolbar-hoverBackground);
}
.monaco-action-bar .actions-container.highlight-toggled .monaco-dropdown-with-default.primary-checked {
	background-color: var(--vscode-actionBar-toggledBackground);
}
.monaco-action-bar .actions-container.highlight-toggled .monaco-dropdown-with-default.primary-checked > .action-container > .action-label.checked {
	background: transparent !important;
}
.monaco-action-bar .actions-container.highlight-toggled .monaco-dropdown-with-default.primary-checked > .action-container > .action-label.checked:not(.disabled):hover {
	background: var(--vscode-toolbar-hoverBackground) !important;
}
.monaco-dropdown-with-default > .dropdown-action-container > .monaco-dropdown > .dropdown-label .codicon[class*='codicon-'] {
	font-size: 12px;
	padding-left: 0px;
	padding-right: 0px;
	line-height: 16px;
	margin-left: -3px;
}
.monaco-dropdown-with-default > .dropdown-action-container > .monaco-dropdown > .dropdown-label > .action-label {
	display: block;
	background-size: 16px;
	background-position: center center;
	background-repeat: no-repeat;
}
`

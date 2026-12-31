// The looks of the shell. Condensed from vscode/src/vs/workbench/browser/media/{style,part}.css, the media folders of
// vscode/src/vs/workbench/browser/parts/* and vscode/src/vs/base/browser/ui/splitview/paneview.css (MIT).
package workbench

import "hc:base_ui"

@(init, private = "file")
register :: proc "contextless" () {
	base_ui.register_widget_css("~workbench-shell", SHELL_CSS)
	base_ui.register_widget_css("~workbench-shell-bars", BARS_CSS)
	base_ui.register_widget_css("~workbench-shell-views", VIEWS_CSS)
	base_ui.register_widget_css("~workbench-shell-notifications", NOTIFICATIONS_CSS)
}

@(private = "file")
SHELL_CSS :: `
html, body { width: 100%; height: 100%; margin: 0; padding: 0; overflow: hidden; }
.monaco-workbench {
	position: absolute; top: 0; left: 0; width: 100%; height: 100%; overflow: hidden; z-index: 1;
	font-size: 13px; line-height: 1.4em; color: var(--vscode-foreground); background-color: var(--vscode-editor-background);
	user-select: none; cursor: default; outline: none;
	--vscode-shadow-sm: 0 0 4px rgba(0, 0, 0, 0.08);
	--vscode-shadow-md: 0 0 6px rgba(0, 0, 0, 0.08);
	--vscode-shadow-lg: 0 0 12px rgba(0, 0, 0, 0.14);
	--vscode-shadow-xl: 0 0 20px rgba(0, 0, 0, 0.15);
	--activity-bar-width: 48px;
}
.monaco-workbench.mac { font-family: -apple-system, BlinkMacSystemFont, sans-serif; --monaco-monospace-font: "SF Mono", Monaco, Menlo, Courier, monospace; }
.monaco-workbench.windows { font-family: "Segoe WPC", "Segoe UI", sans-serif; --monaco-monospace-font: Consolas, "Courier New", monospace; }
.monaco-workbench.linux { font-family: system-ui, "Ubuntu", "Droid Sans", sans-serif; --monaco-monospace-font: "Ubuntu Mono", "Liberation Mono", "DejaVu Sans Mono", "Courier New", monospace; }
.monaco-workbench.no-shadows {
	--vscode-shadow-sm: none; --vscode-shadow-md: none; --vscode-shadow-lg: none; --vscode-shadow-xl: none;
}
.monaco-workbench img { border: 0; }
.monaco-workbench label { cursor: pointer; }
.monaco-workbench a { text-decoration: none; }
.monaco-workbench a:active { color: inherit; background-color: inherit; }
.monaco-workbench a.monaco-link { color: var(--vscode-textLink-foreground); cursor: pointer; }
.monaco-workbench a.monaco-link:hover { color: var(--vscode-textLink-activeForeground); text-decoration: underline; }
.monaco-workbench input { color: inherit; font-family: inherit; font-size: 100%; }
.monaco-workbench table { color: inherit; font-size: inherit; }
.monaco-workbench input::placeholder, .monaco-workbench textarea::placeholder { color: var(--vscode-input-placeholderForeground); }
.monaco-workbench .pointer { cursor: pointer; }
.monaco-workbench .codicon { color: var(--vscode-icon-foreground); }
.monaco-workbench .codicon[class*='codicon-'] { font-size: 16px; }
.monaco-workbench a:focus-visible,
.monaco-workbench [tabindex="0"]:focus,
.monaco-workbench [tabindex="-1"]:focus,
.monaco-workbench .synthetic-focus,
.monaco-workbench button:focus,
.monaco-workbench input[type="text"]:focus,
.monaco-workbench textarea:focus,
.monaco-workbench input[type="checkbox"]:focus {
	outline-width: 1px; outline-style: solid; outline-offset: -1px; outline-color: var(--vscode-focusBorder);
}
.monaco-workbench input[type="checkbox"]:focus { outline-offset: 2px; }
.monaco-workbench [tabindex="0"]:active, .monaco-workbench [tabindex="-1"]:active { outline: 0 !important; }
.monaco-workbench .synthetic-focus :focus { outline: 0 !important; }
.monaco-workbench .monaco-list:focus { outline: 0 !important; }
.monaco-workbench .monaco-list .monaco-list-row .monaco-highlighted-label .highlight { color: var(--vscode-list-highlightForeground); }
.monaco-workbench .monaco-list .monaco-list-row.focused .monaco-highlighted-label .highlight { color: var(--vscode-list-focusHighlightForeground); }
.monaco-workbench .monaco-action-bar:not(.vertical) .action-label:not(.disabled):hover { background-color: var(--vscode-toolbar-hoverBackground); }
.monaco-workbench .monaco-action-bar:not(.vertical) .action-item.active .action-label:not(.disabled) { background-color: var(--vscode-toolbar-activeBackground); }
.monaco-workbench .monaco-action-bar:not(.vertical) .action-item .action-label:hover:not(.disabled) { outline: 1px dashed var(--vscode-toolbar-hoverOutline); outline-offset: -1px; }

.monaco-workbench > .part { position: absolute; box-sizing: border-box; overflow: hidden; }
.monaco-workbench .part > .title { height: 35px; display: flex; box-sizing: border-box; overflow: hidden; padding: 0 8px; }
.monaco-workbench .part > .title > .title-label { line-height: 35px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; padding-left: 12px; }
.monaco-workbench .part > .title > .title-label h2 { font-size: 13px; line-height: 35px; cursor: default; font-weight: 600; margin: 0; overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }
.monaco-workbench .part > .title > .title-actions { height: 35px; padding-left: 5px; display: flex; align-items: center; justify-content: flex-end; flex: 1; }
.monaco-workbench .part > .title > .title-actions.view-actions { flex: 0 0 auto; }
.monaco-workbench .part > .title > .title-actions:empty { padding: 0; }
.monaco-workbench .part > .title > .global-actions { height: 35px; display: flex; align-items: center; }
.monaco-workbench .part > .title .monaco-action-bar .actions-container { justify-content: flex-end; }
.monaco-workbench .part > .title .title-actions .action-item, .monaco-workbench .part > .title .global-actions .action-item { margin-right: 4px; }
.monaco-workbench .part > .title .title-actions .action-label, .monaco-workbench .part > .title .global-actions .action-label { display: block; outline-offset: -2px; }
.monaco-workbench .part > .content { position: relative; font-size: 13px; }
.monaco-workbench .part > .content.drop-target { background-color: var(--vscode-sideBar-dropBackground); }
.monaco-workbench .part.panel > .content.drop-target { background-color: var(--vscode-panelSection-dropBackground); }

.monaco-workbench .part.sidebar { color: var(--vscode-sideBar-foreground); background-color: var(--vscode-sideBar-background); }
.monaco-workbench .part.auxiliarybar { color: var(--vscode-sideBar-foreground); background-color: var(--vscode-sideBar-background); }
.monaco-workbench .part.sidebar > .title, .monaco-workbench .part.auxiliarybar > .title { background-color: var(--vscode-sideBarTitle-background); color: var(--vscode-sideBarTitle-foreground); }
.monaco-workbench .part.panel { background-color: var(--vscode-panel-background); }

.monaco-workbench { background-color: var(--vscode-modernUI-shellBackground, var(--vscode-titleBar-activeBackground)); }
.monaco-workbench > .part.sidebar, .monaco-workbench > .part.auxiliarybar, .monaco-workbench > .part.panel, .monaco-workbench > .part.editor, .monaco-workbench > .part.activitybar { border: 1px solid var(--vscode-surface-border, transparent); border-radius: 8px; }
.monaco-workbench > .part.panel { border-color: var(--vscode-modernPanel-border, var(--vscode-surface-border, transparent)); }
.monaco-workbench > .part.editor { border-color: var(--vscode-editor-border, var(--vscode-surface-border, transparent)); }
.monaco-workbench:not(.nosidebar) > .part.activitybar.left, .monaco-workbench:not(.nosidebar):not(.noactivitybar) > .part.sidebar.right { border-top-right-radius: 0; border-bottom-right-radius: 0; }
.monaco-workbench:not(.nosidebar) > .part.activitybar.right, .monaco-workbench:not(.nosidebar):not(.noactivitybar) > .part.sidebar.left { border-top-left-radius: 0; border-bottom-left-radius: 0; }
.monaco-workbench:not(.noactivitybar) > .part.sidebar.left { border-left: none; }
.monaco-workbench:not(.noactivitybar) > .part.sidebar.right { border-right: none; }
.monaco-workbench.zen-mode > .part { border: none; border-radius: 0; }
.monaco-workbench > .monaco-sash:not(.disabled)::after { content: ''; position: absolute; top: 50%; left: 50%; width: 2px; height: 2px; margin: -1px 0 0 -1px; border-radius: 1px; pointer-events: none; color: var(--vscode-modernSash-gripForeground); background-color: var(--vscode-modernSash-gripForeground); }
.monaco-workbench > .monaco-sash.vertical:not(.disabled)::after { box-shadow: 0 -5px currentColor, 0 5px currentColor; }
.monaco-workbench > .monaco-sash.horizontal:not(.disabled)::after { box-shadow: -5px 0 currentColor, 5px 0 currentColor; }
.monaco-workbench > .monaco-sash.hover::after, .monaco-workbench > .monaco-sash.active::after, .monaco-workbench > .monaco-sash.minimum::after, .monaco-workbench > .monaco-sash.maximum::after { display: none; }
.monaco-workbench .part.panel .monaco-editor, .monaco-workbench .part.panel .monaco-editor .margin, .monaco-workbench .part.panel .monaco-editor .monaco-editor-background { background-color: var(--vscode-panel-background); }
.monaco-workbench .part.auxiliarybar .monaco-editor, .monaco-workbench .part.auxiliarybar .monaco-editor .margin, .monaco-workbench .part.auxiliarybar .monaco-editor .monaco-editor-background { background-color: var(--vscode-sideBar-background); }
`

@(private = "file")
BARS_CSS :: `
.monaco-workbench .part.titlebar { color: var(--vscode-titleBar-activeForeground); background-color: var(--vscode-titleBar-activeBackground); }
.monaco-workbench .part.titlebar.inactive { color: var(--vscode-titleBar-inactiveForeground); background-color: var(--vscode-titleBar-inactiveBackground); }
.monaco-workbench .part.titlebar > .titlebar-container { position: absolute; top: 0; left: 0; width: 100%; height: 100%; box-sizing: border-box; display: flex; align-items: center; justify-content: space-between; overflow: hidden; line-height: 22px; }
.monaco-workbench .titlebar-left, .monaco-workbench .titlebar-center, .monaco-workbench .titlebar-right { display: flex; height: 100%; align-items: center; }
.monaco-workbench .titlebar-left { width: 20%; flex-grow: 2; justify-content: flex-start; }
.monaco-workbench .titlebar-center { width: 60%; max-width: 640px; min-width: 0; margin: 0 10px; justify-content: center; }
.monaco-workbench .titlebar-right { width: 20%; min-width: min-content; flex-grow: 2; justify-content: flex-end; }
.monaco-workbench .titlebar-center > .window-title { flex: 0 1 auto; font-size: 12px; overflow: hidden; white-space: nowrap; text-overflow: ellipsis; margin: 0 auto; }
.monaco-workbench .command-center { display: flex; align-items: center; justify-content: center; flex: 1; min-width: 0; height: 100%; }
.monaco-workbench .command-center .codicon, .monaco-workbench .titlebar-right .codicon { color: inherit; }
.monaco-workbench .command-center .monaco-action-bar .action-item > .action-label { height: 16px; width: 16px; }
.monaco-workbench .command-center-center {
	display: flex; align-items: center; justify-content: center; flex: 0 1 600px; min-width: 0; height: 22px; margin: 0 6px; padding: 0 8px; box-sizing: border-box; overflow: hidden; cursor: pointer; font-size: 12px;
	color: var(--vscode-commandCenter-foreground); background-color: var(--vscode-commandCenter-background); border: 1px solid var(--vscode-commandCenter-border); border-radius: 6px;
}
.monaco-workbench .command-center-center:hover { color: var(--vscode-commandCenter-activeForeground); background-color: var(--vscode-commandCenter-activeBackground); border-color: var(--vscode-commandCenter-activeBorder); }
.monaco-workbench .part.titlebar.inactive .command-center-center { color: var(--vscode-commandCenter-inactiveForeground); border-color: var(--vscode-commandCenter-inactiveBorder); }
.monaco-workbench .command-center-center .search-icon { font-size: 14px !important; opacity: 0.8; margin: auto 3px; }
.monaco-workbench .command-center-center .search-label { overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }
.monaco-workbench .part.titlebar.narrow .command-center-center { flex: 1 1 0; }
.monaco-workbench .titlebar-right > .action-toolbar-container { display: flex; justify-content: center; }
.monaco-workbench .titlebar .monaco-toolbar .actions-container { gap: 4px; }
.monaco-workbench .titlebar .manage-button { display: flex; align-items: center; justify-content: center; width: 22px; height: 22px; margin: 0 8px 0 4px; border-radius: 5px; cursor: pointer; }
.monaco-workbench .titlebar .manage-button:hover { background-color: var(--vscode-toolbar-hoverBackground); }
.monaco-workbench.linux .titlebar-left, .monaco-workbench.windows .titlebar-left { min-width: min-content; }
.monaco-workbench .titlebar .title-menus { display: flex; flex-shrink: 0; align-items: center; height: 100%; margin-left: 6px; font-size: 13px; }
.monaco-workbench .titlebar .title-menu { display: flex; align-items: center; height: 22px; padding: 0 8px; border-radius: 5px; white-space: nowrap; cursor: default; }
.monaco-workbench .titlebar .title-menu:hover, .monaco-workbench .titlebar .title-menu.open { color: var(--vscode-menubar-selectionForeground); background-color: var(--vscode-menubar-selectionBackground); }
.monaco-workbench .titlebar .window-controls { display: flex; flex-shrink: 0; height: 100%; margin-left: 6px; }
.monaco-workbench .titlebar .window-button { display: flex; align-items: center; justify-content: center; width: 46px; height: 100%; cursor: default; }
.monaco-workbench .titlebar .window-button:hover { background-color: var(--vscode-toolbar-hoverBackground); }
.monaco-workbench .titlebar .window-close:hover { color: white; background-color: #e81123e6; }

.monaco-workbench .part.activitybar { background-color: var(--vscode-activityBar-background); }
.monaco-workbench .activitybar > .content { height: 100%; display: flex; flex-direction: column; justify-content: space-between; }
.monaco-workbench .activitybar > .content > .composite-bar { margin-bottom: auto; min-height: 0; flex: 1; overflow: hidden; }
.monaco-workbench .activitybar .monaco-action-bar { text-align: left; }
.monaco-workbench .activitybar .action-item { display: block; position: relative; cursor: pointer; }
.monaco-workbench .activitybar .action-item:focus { outline: 0 !important; }
.monaco-workbench .activitybar .monaco-action-bar .action-label { position: relative; z-index: 1; display: flex; overflow: hidden; width: 46px; height: 46px; margin: 0; padding: 0; box-sizing: border-box; align-items: center; justify-content: center; border-radius: 0; font-size: 24px; color: var(--vscode-activityBar-inactiveForeground); }
.monaco-workbench .activitybar .monaco-action-bar .action-label.codicon { font-size: 24px; }
.monaco-workbench .activitybar .action-item.checked .action-label, .monaco-workbench .activitybar .action-item:hover .action-label, .monaco-workbench .activitybar .action-item:focus .action-label { color: var(--vscode-activityBar-foreground); }
.monaco-workbench .activitybar .action-item.checked::after, .monaco-workbench .activitybar .action-item:hover::after { content: ''; position: absolute; top: 5px; left: 5px; width: 36px; height: 36px; z-index: 0; border-radius: 6px; background-color: var(--vscode-modernActivityBarItem-hoverBackground); }
.monaco-workbench .activitybar .action-item.checked::after { background-color: var(--vscode-modernActivityBarItem-activeBackground); }
.monaco-workbench .activitybar .action-item .active-item-indicator { position: absolute; top: 0; left: 0; width: 100%; height: 100%; pointer-events: none; z-index: 2; }
.monaco-workbench .activitybar .action-item:focus:not(.clicked) .active-item-indicator::before { content: ""; position: absolute; top: 5px; left: 5px; width: 36px; height: 36px; box-sizing: border-box; border: 1px solid var(--vscode-activityBar-activeFocusBorder, var(--vscode-focusBorder)); border-radius: 6px; }
.monaco-workbench.hc-black .activitybar .action-item:hover .action-label, .monaco-workbench.hc-light .activitybar .action-item:hover .action-label { outline: 1px dashed var(--vscode-contrastActiveBorder); outline-offset: -6px; }
.monaco-workbench .composite-bar .badge { position: absolute; top: 0; left: 0; width: 100%; height: 100%; margin: 0; overflow: hidden; z-index: 2; pointer-events: none; }
.monaco-workbench .activitybar .badge .badge-content { position: absolute; top: 24px; right: 8px; font-size: 9px; font-weight: 600; min-width: 8px; height: 16px; line-height: 16px; padding: 0 4px; border-radius: 20px; text-align: center; color: var(--vscode-activityBarBadge-foreground); background-color: var(--vscode-activityBarBadge-background); }
.monaco-workbench .activitybar .badge .badge-content.dot { top: 28px; right: 10px; min-width: 0; width: 8px; height: 8px; padding: 0; }
.monaco-workbench .activitybar .badge .codicon.badge-content { font-size: 13px; font-weight: normal; padding: 0; min-width: 16px; }
.monaco-workbench .composite-bar .action-item.drop-before::before, .monaco-workbench .composite-bar .action-item.drop-after::after { content: ''; position: absolute; z-index: 3; pointer-events: none; }
.monaco-workbench .activitybar .action-item.drop-before::before { top: 0; left: 0; width: 46px; height: 2px; background-color: var(--vscode-activityBar-dropBorder); }
.monaco-workbench .activitybar .action-item.drop-after::after { top: auto; bottom: 0; left: 0; z-index: 3; width: 46px; height: 2px; border-radius: 0; background-color: var(--vscode-activityBar-dropBorder); }

.monaco-workbench .title > .composite-bar-container { display: flex; flex: 0 1 auto; min-width: 0; overflow: hidden; }
.monaco-workbench .title .composite-bar > .monaco-action-bar { line-height: 27px; height: 35px; }
.monaco-workbench .title .composite-bar .actions-container { justify-content: flex-start !important; }
.monaco-workbench .title .composite-bar .action-item { position: relative; display: flex; align-items: center; height: 35px; padding: 0 10px; margin: 0 !important; font-size: 13px; box-sizing: border-box; cursor: pointer; }
.monaco-workbench .title .composite-bar .action-item.icon { padding: 0 6px; }
.monaco-workbench .title .composite-bar .action-item:focus { outline: none !important; }
.monaco-workbench .title .composite-bar .action-item .action-label { margin: 0; padding: 0 !important; background: none !important; position: relative; z-index: 1; outline: none !important; font-size: 13px; line-height: 35px; border-radius: 0; color: var(--vscode-panelTitle-inactiveForeground); }
.monaco-workbench .title .composite-bar .action-item .action-label.codicon { font-size: 16px; line-height: 16px; }
.monaco-workbench .title .composite-bar .action-item.checked .action-label, .monaco-workbench .title .composite-bar .action-item:hover .action-label, .monaco-workbench .title .composite-bar .action-item:focus .action-label { color: var(--vscode-panelTitle-activeForeground); }
.monaco-workbench .title .composite-bar .action-item .active-item-indicator { position: absolute; left: 1px; right: 1px; top: 5px; height: 25px; box-sizing: border-box; border-radius: 6px; pointer-events: none; }
.monaco-workbench .title .composite-bar .action-item.checked .active-item-indicator { background-color: var(--vscode-modernTab-activeBackground); }
.monaco-workbench .title .composite-bar .action-item:focus:not(.clicked) .active-item-indicator { border: 1px solid var(--vscode-focusBorder); }
.monaco-workbench .title .composite-bar .action-item > .badge { position: relative; z-index: 1; width: auto; height: auto; margin-left: 8px; display: flex; align-items: center; }
.monaco-workbench .title .composite-bar .action-item > .badge .badge-content { padding: 3px 5px; border-radius: 11px; font-size: 11px; min-width: 18px; height: 18px; line-height: 12px; font-weight: normal; text-align: center; display: inline-block; box-sizing: border-box; color: var(--vscode-panelTitleBadge-foreground, var(--vscode-badge-foreground)); background-color: var(--vscode-panelTitleBadge-background, var(--vscode-badge-background)); }
.monaco-workbench .title .composite-bar .action-item > .badge .badge-content.dot { min-width: 0; width: 8px; height: 8px; padding: 0; }
.monaco-workbench .title .composite-bar .action-item > .badge .codicon.badge-content { padding: 3px; font-size: 12px; }
.monaco-workbench .title .composite-bar .action-item.drop-before::before { top: 6px; left: 0; width: 2px; height: 23px; background-color: var(--vscode-panelTitle-activeBorder); }
.monaco-workbench .title .composite-bar .action-item.drop-after::after { top: 6px; right: 0; width: 2px; height: 23px; background-color: var(--vscode-panelTitle-activeBorder); }

.monaco-workbench .part.statusbar { cursor: default; font-size: 12px; display: flex; padding: 0 4px 2px; overflow: hidden; color: var(--vscode-statusBar-foreground); background-color: var(--vscode-statusBar-background); }
.monaco-workbench .part.statusbar.no-folder { color: var(--vscode-statusBar-noFolderForeground); background-color: var(--vscode-statusBar-noFolderBackground); }
.monaco-workbench .statusbar > .items-container { display: flex; }
.monaco-workbench .statusbar > .left-items { flex-grow: 1; }
.monaco-workbench .statusbar > .right-items { flex-wrap: wrap; flex-direction: row-reverse; }
.monaco-workbench .statusbar-item { display: inline-block; line-height: 22px; height: 100%; max-width: 40vw; font-variant-numeric: tabular-nums; }
.monaco-workbench .statusbar-item.left.first-visible-item { padding-left: 2px; }
.monaco-workbench .statusbar-item.right.last-visible-item { padding-right: 2px; }
.monaco-workbench .statusbar-item > .statusbar-item-label { cursor: pointer; display: flex; height: 100%; margin: 0 3px; padding: 0 5px; white-space: pre; align-items: center; text-overflow: ellipsis; overflow: hidden; color: inherit; border-radius: 4px; }
.monaco-workbench .statusbar-item.compact-left > .statusbar-item-label { margin: 0 5px 0 0; padding: 0 3px; }
.monaco-workbench .statusbar-item.has-background-color > .statusbar-item-label { margin: 0; padding: 0 10px; }
.monaco-workbench .statusbar-item > .statusbar-item-label.disabled { cursor: default; }
.monaco-workbench .statusbar-item .codicon { text-align: center; color: inherit; font-size: 14px !important; }
.monaco-workbench .statusbar-item > .statusbar-item-label:hover:not(.disabled) { color: var(--vscode-statusBarItem-hoverForeground); background-color: var(--vscode-statusBarItem-hoverBackground); outline: 1px dashed var(--vscode-contrastActiveBorder, transparent); outline-offset: -1px; }
.monaco-workbench .statusbar-item > .statusbar-item-label:active:not(.disabled) { background-color: var(--vscode-statusBarItem-activeBackground); }
.monaco-workbench .statusbar-item.warning-kind { color: var(--vscode-statusBarItem-warningForeground); background-color: var(--vscode-statusBarItem-warningBackground); }
.monaco-workbench .statusbar-item.warning-kind > .statusbar-item-label:hover:not(.disabled) { color: var(--vscode-statusBarItem-warningHoverForeground); background-color: var(--vscode-statusBarItem-warningHoverBackground); }
.monaco-workbench .statusbar-item.error-kind { color: var(--vscode-statusBarItem-errorForeground); background-color: var(--vscode-statusBarItem-errorBackground); }
.monaco-workbench .statusbar-item.error-kind > .statusbar-item-label:hover:not(.disabled) { color: var(--vscode-statusBarItem-errorHoverForeground); background-color: var(--vscode-statusBarItem-errorHoverBackground); }
.monaco-workbench .statusbar-item.prominent-kind { color: var(--vscode-statusBarItem-prominentForeground); background-color: var(--vscode-statusBarItem-prominentBackground); }
.monaco-workbench .statusbar-item.prominent-kind > .statusbar-item-label:hover:not(.disabled) { color: var(--vscode-statusBarItem-prominentHoverForeground); background-color: var(--vscode-statusBarItem-prominentHoverBackground); }
.monaco-workbench .statusbar-item.remote-kind { color: var(--vscode-statusBarItem-remoteForeground); background-color: var(--vscode-statusBarItem-remoteBackground); }
.monaco-workbench .statusbar-item.remote-kind > .statusbar-item-label:hover:not(.disabled) { color: var(--vscode-statusBarItem-remoteHoverForeground); background-color: var(--vscode-statusBarItem-remoteHoverBackground); }
.monaco-workbench .statusbar-item.offline-kind { color: var(--vscode-statusBarItem-offlineForeground); background-color: var(--vscode-statusBarItem-offlineBackground); }
.monaco-workbench .statusbar-item.offline-kind > .statusbar-item-label:hover:not(.disabled) { color: var(--vscode-statusBarItem-offlineHoverForeground); background-color: var(--vscode-statusBarItem-offlineHoverBackground); }
`

@(private = "file")
VIEWS_CSS :: `
.monaco-pane-view { width: 100%; height: 100%; --pane-header-size: 28px; }
.monaco-pane-view .pane { position: relative; overflow: hidden; width: 100%; height: 100%; display: flex; flex-direction: column; box-sizing: border-box; }
.monaco-pane-view .pane.horizontal:not(.expanded) { flex-direction: row; }
.monaco-pane-view .pane > .pane-header { position: relative; height: 28px; line-height: 28px; flex: 0 0 auto; font-size: 13px; font-weight: 600; overflow: hidden; display: flex; cursor: pointer; align-items: center; box-sizing: border-box; }
.monaco-pane-view .pane.vertical > .pane-header::before { content: ""; position: absolute; top: 0; left: 8px; right: 8px; border-top: var(--pane-header-border); border-top-color: var(--vscode-surface-border, transparent); pointer-events: none; }
.monaco-pane-view .split-view-view:first-of-type > .pane > .pane-header::before { display: none; }
.monaco-pane-view .split-view-view:first-of-type > .pane { border-left: none !important; }
.monaco-pane-view .pane > .pane-header.not-collapsible { cursor: default; }
.monaco-pane-view .pane > .pane-header.not-collapsible .twisty-container { display: none; }
.monaco-pane-view .pane > .pane-header.not-collapsible > .title { margin-left: 8px; }
.monaco-pane-view .pane > .pane-header.hidden { display: none; }
.monaco-pane-view .pane > .pane-header > .title { margin: 0; font-size: 13px; font-weight: 600; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; min-width: 3ch; }
.monaco-pane-view .pane > .pane-header > .twisty-container { flex: 0 0 auto; display: flex; margin: 0 2px; }
.monaco-pane-view .pane > .pane-header > .icon { display: none; width: 16px; height: 16px; }
.monaco-pane-view .pane.horizontal:not(.expanded) > .pane-header { flex-direction: column; height: 100%; width: 28px; }
.monaco-pane-view .pane.horizontal:not(.expanded) > .pane-header > .icon { display: inline; margin-top: 4px; }
.monaco-pane-view .pane.horizontal:not(.expanded) > .pane-header > .title, .monaco-pane-view .pane.horizontal:not(.expanded) > .pane-header > .description, .monaco-pane-view .pane > .pane-header:not(.expanded) > .description { display: none; }
.monaco-pane-view .pane > .pane-header > .description { display: block; font-weight: normal; margin-left: 10px; color: var(--vscode-descriptionForeground); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; flex-shrink: 100000; }
.monaco-pane-view .pane > .pane-header > .actions { display: none; margin-left: auto; margin-right: 8px; flex: 0 0 auto; }
.monaco-pane-view .pane > .pane-header > .actions .action-item { margin-right: 4px; }
.monaco-pane-view .pane > .pane-header > .actions .action-label { padding: 2px; }
.monaco-pane-view .pane:hover > .pane-header.expanded > .actions, .monaco-pane-view .pane:focus-within > .pane-header.expanded > .actions, .monaco-pane-view .pane > .pane-header.focused.expanded > .actions { display: block; }
.monaco-pane-view .pane > .pane-body { position: relative; overflow: hidden; flex: 1; min-height: 0; }
.monaco-pane-view .pane .monaco-progress-container { position: absolute; left: 0; top: 20px; z-index: 5; }
.monaco-pane-view .pane.merged-header .monaco-progress-container { top: -2px; }
.monaco-pane-view.animated .split-view-view { transition: height 0.15s ease-out, top 0.15s ease-out; }
.monaco-reduce-motion .monaco-pane-view .split-view-view { transition: none !important; }

.monaco-workbench .composite.viewlet { position: relative; overflow: hidden; }
.monaco-workbench .pane-body > .view-content { position: relative; overflow: hidden; }
.monaco-workbench .pane-body > .view-message { padding: 4px 22px; line-height: 18px; color: var(--vscode-descriptionForeground); overflow-wrap: break-word; }
.monaco-workbench .pane-body > .welcome-view { width: 100%; height: 100%; box-sizing: border-box; overflow-y: auto; }
.monaco-workbench .pane-body:not(.welcome) > .welcome-view, .monaco-workbench .pane-body.welcome > :not(.welcome-view) { display: none !important; }
.monaco-workbench .welcome-view-content { display: flex; flex-direction: column; padding: 0 20px 1em 20px; box-sizing: border-box; align-items: center; }
.monaco-workbench .welcome-view-content > * { margin: 1em 0 0 0; }
.monaco-workbench .welcome-view-content > p { width: 100%; line-height: 1.4em; overflow-wrap: break-word; }
.monaco-workbench .welcome-view-content > .button-container { width: 100%; max-width: 300px; }
.monaco-workbench .welcome-view.wide .welcome-view-content > .button-container { max-width: 100%; display: flex; }
.monaco-workbench .welcome-view-content > .button-container > .monaco-button { max-width: 300px; }
.monaco-workbench .welcome-view-content > p .codicon[class*='codicon-'] { font-size: 13px; line-height: 1.4em; vertical-align: bottom; }
.monaco-workbench .empty-pane-message-area { position: absolute; top: 0; left: 0; width: 100%; height: 100%; display: flex; align-items: center; justify-content: center; }
.monaco-workbench .empty-pane-message { margin: 12px; text-align: center; color: var(--vscode-descriptionForeground); }
`

@(private = "file")
NOTIFICATIONS_CSS :: `
.monaco-workbench > .notifications-toasts { position: absolute; z-index: 2545; right: 7px; bottom: 31px; width: 450px; max-width: calc(100% - 6px); }
.monaco-workbench.nostatusbar > .notifications-toasts { bottom: 3px; }
.monaco-workbench > .notifications-center { position: absolute; z-index: 2545; right: 11px; bottom: 35px; width: 450px; max-width: calc(100% - 14px); overflow: hidden; border: 1px solid var(--vscode-notificationCenter-border, var(--vscode-editorWidget-border)); border-radius: 4px; box-shadow: var(--vscode-shadow-lg); box-sizing: border-box; color: var(--vscode-notifications-foreground); background-color: var(--vscode-notifications-background); }
.monaco-workbench.nostatusbar > .notifications-center { bottom: 11px; }
.monaco-workbench .notifications-center-header { display: flex; align-items: center; padding: 0 5px 0 8px; height: 35px; color: var(--vscode-notificationCenterHeader-foreground); background-color: var(--vscode-notificationCenterHeader-background); }
.monaco-workbench .notifications-center-header-title { text-transform: uppercase; font-size: 11px; }
.monaco-workbench .notifications-center-header-toolbar { flex: 1; display: flex; justify-content: flex-end; }
.monaco-workbench .notifications-list-container { max-height: 400px; overflow-y: auto; color: var(--vscode-notifications-foreground); background-color: var(--vscode-notifications-background); }
.monaco-workbench .notification-row { border-bottom: 1px solid var(--vscode-notifications-border); }
.monaco-workbench .notification-row:last-child { border-bottom: none; }
.monaco-workbench .notification-toast { position: relative; margin: 4px; overflow: hidden; border: 1px solid var(--vscode-notificationToast-border, transparent); border-radius: 4px; box-shadow: var(--vscode-shadow-lg); color: var(--vscode-notifications-foreground); background-color: var(--vscode-notifications-background); }
.monaco-workbench .notification-list-item { position: relative; display: flex; flex-direction: column; padding: 10px 5px; box-sizing: border-box; }
.monaco-workbench .notification-list-item-main-row { display: flex; }
.monaco-workbench .notification-list-item-icon.codicon { display: flex; align-items: center; justify-content: center; flex: 0 0 18px; height: 22px; margin: 0 4px; font-size: 18px; }
.monaco-workbench .notification-list-item-icon.codicon-error { color: var(--vscode-notificationsErrorIcon-foreground); }
.monaco-workbench .notification-list-item-icon.codicon-warning { color: var(--vscode-notificationsWarningIcon-foreground); }
.monaco-workbench .notification-list-item-icon.codicon-info { color: var(--vscode-notificationsInfoIcon-foreground); }
.monaco-workbench .notification-list-item-message { flex: 1; min-width: 0; line-height: 22px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; user-select: text; }
.monaco-workbench .expanded .notification-list-item-message { white-space: normal; overflow-wrap: break-word; }
.monaco-workbench .notification-list-item-message a { color: var(--vscode-notificationLink-foreground); cursor: pointer; }
.monaco-workbench .notification-list-item-message a:hover { text-decoration: underline; }
.monaco-workbench .notification-list-item-toolbar-container { display: flex; height: 22px; opacity: 0; }
.monaco-workbench .notification-list-item:hover .notification-list-item-toolbar-container, .monaco-workbench :focus-within > .notification-list-item .notification-list-item-toolbar-container, .monaco-workbench .expanded .notification-list-item-toolbar-container { opacity: 1; }
.monaco-workbench .notification-action.codicon { width: 16px; height: 16px; padding: 3px; margin-left: 4px; border-radius: 5px; cursor: pointer; }
.monaco-workbench .notification-action.codicon:hover { background-color: var(--vscode-toolbar-hoverBackground); }
.monaco-workbench .notification-list-item-details-row { display: none; align-items: center; padding-left: 5px; overflow: hidden; }
.monaco-workbench .expanded .notification-list-item-details-row { display: flex; }
.monaco-workbench .notification-list-item-source { flex: 1; font-size: 12px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.monaco-workbench .notification-list-item-buttons-container { display: flex; flex-wrap: wrap; justify-content: flex-end; }
.monaco-workbench .notification-list-item-buttons-container > .monaco-button { width: auto; margin: 4px 5px; padding: 4px 10px; display: inline-block; font-size: 12px; overflow: hidden; text-overflow: ellipsis; }
.monaco-workbench .notifications-list-container .progress-bit, .monaco-workbench .notification-toast .progress-bit { bottom: 0; }
`

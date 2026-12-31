// Written for Hypercode; condensed from vscode/src/vs/workbench/contrib/{search/browser/media/searchview,searchEditor/browser/media/
// searchEditor}.css (MIT)
package wb_search

import ui "hc:base_ui"

@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("~search", CSS)}

@(private = "file")
CSS :: `
.search-view { display: flex; flex-direction: column; width: 100%; height: 100%; overflow: hidden; }
.search-view > .search-widgets-container { flex: none; margin: 0 12px 0 2px; padding-top: 6px; }
.search-view > .messages { flex: none; margin: 0; }
.search-view > .messages > .message { padding: 6px 22px 8px; line-height: 1.4em; overflow-wrap: anywhere; user-select: text; }
.search-view > .messages > .message:empty { display: none; }
.search-view > .messages > .warning > .codicon { margin-right: 4px; color: var(--vscode-editorWarning-foreground); vertical-align: text-bottom; }
.search-view .message-link { color: var(--vscode-textLink-foreground); cursor: pointer; text-decoration: underline; }
.search-view .message-link:hover { color: var(--vscode-textLink-activeForeground); }
.search-view > .results {
	flex: 1; min-height: 0; overflow: hidden;
	--trees-bg-override: transparent;
	--trees-fg-override: var(--vscode-sideBar-foreground, var(--vscode-foreground));
	--trees-bg-muted-override: var(--vscode-list-hoverBackground);
	--trees-selected-bg-override: var(--vscode-list-inactiveSelectionBackground);
	--trees-selected-fg-override: var(--vscode-list-inactiveSelectionForeground, inherit);
	--trees-focus-ring-color-override: var(--vscode-list-focusOutline, transparent);
	--trees-font-family-override: inherit;
	--trees-font-size-override: inherit;
	--trees-border-radius-override: 0px;
	--trees-padding-inline-override: 0px;
	--trees-item-margin-x-override: 0px;
}
.search-view > .results:focus-within {
	--trees-selected-bg-override: var(--vscode-list-activeSelectionBackground);
	--trees-selected-fg-override: var(--vscode-list-activeSelectionForeground);
}
.hc-black .search-view > .results, .hc-light .search-view > .results { --search-match-border: 1px dotted var(--vscode-contrastActiveBorder, transparent); }

.search-widgets-container .search-widget { position: relative; display: flex; }
.search-widgets-container .search-rows { flex: 1; min-width: 0; }
.search-widgets-container .search-container { display: flex; }
.search-widgets-container .input-box { flex: 1; min-width: 0; }
.search-widgets-container .monaco-findInput, .search-widgets-container .input-box > .monaco-inputbox { width: 100%; }
.search-widgets-container .monaco-inputbox > .ibwrapper > .mirror { max-height: 134px; }
.search-widgets-container .replace-container { display: flex; margin-top: 6px; }
.search-widgets-container .search-button {
	flex: none; display: flex; align-items: center; justify-content: center; width: 22px; height: 22px; box-sizing: border-box;
	border-radius: 5px; cursor: pointer; color: var(--vscode-icon-foreground);
}
.search-widgets-container .search-button:hover { background-color: var(--vscode-toolbar-hoverBackground); }
.search-widgets-container .search-button:focus-visible { outline: 1px solid var(--vscode-focusBorder); outline-offset: -1px; }
.search-widgets-container .search-button.disabled { opacity: 0.4; cursor: default; }
.search-widgets-container .toggle-replace-button { width: 16px; height: auto; margin-right: 2px; border-radius: 0; }
.search-widgets-container .replace-all-button { margin: 2px 0 0 4px; }
.search-widgets-container .query-details-row { display: flex; justify-content: flex-end; height: 16px; }
.search-widgets-container .query-details-row > .more { height: 16px; }
.search-widgets-container .query-details { margin: 0 0 6px 18px; }
.search-widgets-container .file-types > h4 { margin: 0; padding: 4px 0 0; font-size: 11px; font-weight: normal; line-height: 1.4em; text-overflow: ellipsis; overflow: hidden; white-space: nowrap; }
.search-widgets-container .pattern-row { display: flex; align-items: center; }
.search-widgets-container .pattern-row > .monaco-custom-toggle { margin-left: 4px; }

.search-editor { display: flex; flex-direction: column; width: 100%; height: 100%; overflow: hidden; background-color: var(--vscode-editor-background); }
.search-editor > .search-widgets-container { flex: none; padding: 12px 24px 0 16px; box-sizing: border-box; }
.search-editor .query-details { margin-left: 0; }
.search-editor .context-lines > .monaco-inputbox { width: 80px; }
.search-editor > .search-editor-message { flex: none; padding: 0 16px 6px; color: var(--vscode-descriptionForeground); }
.search-editor > .search-results { flex: 1; min-height: 0; overflow: hidden; }
.monaco-editor .searchEditorFindMatch { background-color: var(--vscode-searchEditor-findMatchBackground); border: 1px solid var(--vscode-searchEditor-findMatchBorder, transparent); box-sizing: border-box; }
.monaco-editor .searchEditorPath { color: var(--vscode-textLink-foreground); font-weight: bold; }
`

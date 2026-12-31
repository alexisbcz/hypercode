// Ported from vscode/src/vs/workbench/contrib/extensions/browser/media/{extension,extensionsViewlet,extensionEditor}.css (MIT), much shortened
package wb_extensions

import "hc:base_ui"

@(init, private = "file")
register_css :: proc "contextless" () {base_ui.register_widget_css("~extensions", CSS)}

@(private = "file")
CSS :: `
.extensions-view { display: flex; flex-direction: column; width: 100%; height: 100%; overflow: hidden; }
.extensions-search { flex: none; display: flex; align-items: center; gap: 4px; padding: 6px 10px 8px 12px; }
.extensions-search-input { flex: 1; min-width: 0; }
.extensions-search-input .monaco-inputbox { width: 100%; }
.extensions-filter-button { flex: none; width: 22px; height: 22px; display: flex; align-items: center; justify-content: center; border-radius: 5px; cursor: pointer; color: var(--vscode-icon-foreground); }
.extensions-filter-button:hover { background-color: var(--vscode-toolbar-hoverBackground); }
.extensions-list { flex: 1; min-height: 0; display: flex; flex-direction: column; overflow-x: hidden; overflow-y: auto; outline: none; }
.extensions-header { flex: none; padding: 2px 14px 4px 14px; font-size: 11px; font-weight: 600; color: var(--vscode-descriptionForeground); }
.extensions-message { flex: none; padding: 6px 14px 10px 14px; line-height: 1.5; white-space: pre-wrap; color: var(--vscode-descriptionForeground); }
.extensions-message.after { order: 3; padding-top: 12px; }
.extensions-rows { flex: none; }
.extensions-footer { flex: none; padding: 4px 14px 10px 14px; color: var(--vscode-descriptionForeground); }
.extension-row { position: relative; display: flex; height: 76px; padding: 0 10px 0 14px; box-sizing: border-box; align-items: center; cursor: pointer; overflow: hidden; }
.extension-row:hover { background-color: var(--vscode-list-hoverBackground); }
.extension-row.focused { background-color: var(--vscode-list-inactiveSelectionBackground); }
.extensions-list:focus .extension-row.focused { background-color: var(--vscode-list-activeSelectionBackground); color: var(--vscode-list-activeSelectionForeground); }
.extension-icon { flex: none; width: 42px; height: 42px; margin-right: 12px; display: flex; align-items: center; justify-content: center; }
.extension-icon img { width: 42px; height: 42px; object-fit: contain; }
.extension-icon .codicon { font-size: 32px; opacity: 0.6; }
.extension-row.disabled .extension-icon, .extension-row.disabled .extension-top, .extension-row.disabled .extension-text { opacity: 0.6; }
.extension-body { flex: 1; min-width: 0; }
.extension-top, .extension-bottom { display: flex; align-items: center; height: 20px; }
.extension-top > .extension-name { flex: 0 1 auto; min-width: 40px; font-weight: 600; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.extension-top > .extension-version { flex: none; margin-left: 6px; font-size: 11px; opacity: 0.75; white-space: nowrap; }
.extension-numbers { display: flex; align-items: center; margin-left: auto; padding-left: 8px; font-size: 11px; opacity: 0.8; white-space: nowrap; }
.extension-number { display: flex; align-items: center; margin-left: 7px; }
.extension-number .codicon { font-size: 12px; margin-right: 3px; }
.extension-text { height: 18px; line-height: 18px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.extension-publisher { flex: 0 1 auto; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; opacity: 0.85; font-size: 12px; }
.extension-publisher.verified { color: var(--vscode-textLink-foreground); opacity: 1; }
.extensions-list:focus .extension-row.focused .extension-publisher.verified { color: inherit; }
.extension-status { flex: 1 1 auto; min-width: 0; margin: 0 6px 0 10px; font-size: 11px; text-align: right; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; color: var(--vscode-descriptionForeground); }
.extension-status.warning { color: var(--vscode-editorWarning-foreground); }
.extension-button { flex: none; height: 18px; line-height: 18px; padding: 0 7px; border-radius: 4px; font-size: 11px; white-space: nowrap; cursor: pointer; color: var(--vscode-button-foreground); background-color: var(--vscode-button-background); }
.extension-button:hover { background-color: var(--vscode-button-hoverBackground); }
.extension-button.secondary { color: var(--vscode-button-secondaryForeground); background-color: var(--vscode-button-secondaryBackground); }
.extension-button.secondary:hover { background-color: var(--vscode-button-secondaryHoverBackground); }
.extension-gear { flex: none; width: 20px; height: 20px; margin-left: 4px; display: flex; align-items: center; justify-content: center; border-radius: 4px; cursor: pointer; }
.extension-gear:hover { background-color: var(--vscode-toolbar-hoverBackground); }
:is(.extensions-view, .extension-details) a:focus-visible { outline: 1px solid var(--vscode-focusBorder); outline-offset: -1px; }

.extension-details { position: relative; overflow-x: hidden; overflow-y: auto; box-sizing: border-box; outline: none; color: var(--vscode-editor-foreground); background-color: var(--vscode-editor-background); }
.extension-head { display: flex; padding: 22px 26px 14px 26px; }
.extension-head > .extension-icon { width: 96px; height: 96px; margin-right: 22px; }
.extension-head > .extension-icon img { width: 96px; height: 96px; }
.extension-head > .extension-icon .codicon { font-size: 64px; }
.extension-about { flex: 1; min-width: 0; }
.extension-title { display: flex; align-items: center; min-height: 30px; }
.extension-title > .extension-name { font-size: 24px; font-weight: 600; line-height: 30px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; user-select: text; cursor: text; }
.extension-badge { flex: none; margin-left: 10px; padding: 2px 6px; border-radius: 4px; font-size: 11px; color: var(--vscode-badge-foreground); background-color: var(--vscode-badge-background); }
.extension-line { display: flex; align-items: center; height: 24px; }
.extension-line > .extension-publisher { font-size: 13px; }
.extension-line > .extension-version { flex: none; margin-left: 12px; opacity: 0.8; }
.extension-line > .extension-numbers { margin-left: 6px; font-size: 12px; }
.extension-about > .extension-text { height: auto; white-space: normal; line-height: 1.45; padding: 2px 0 10px 0; user-select: text; cursor: text; }
.extension-actions { display: flex; align-items: center; height: 26px; }
.extension-actions > .extension-button { height: 26px; line-height: 26px; padding: 0 14px; margin-right: 8px; font-size: 13px; border-radius: 5px; }
.extension-actions > .extension-gear { width: 26px; height: 26px; margin-left: 0; }
.extension-actions > .extension-status { flex: 0 1 auto; text-align: left; font-size: 12px; }
.extension-note { margin: 0 26px 12px 26px; padding: 8px 12px; border-radius: 6px; line-height: 1.5; background-color: var(--vscode-textBlockQuote-background); }
.extension-note.warning { border-left: 3px solid var(--vscode-editorWarning-foreground); }
.extension-tabs { display: flex; height: 34px; padding: 0 20px; border-bottom: 1px solid var(--vscode-panel-border, rgba(128,128,128,0.35)); }
.extension-tab { position: relative; padding: 0 8px; line-height: 34px; cursor: pointer; color: var(--vscode-descriptionForeground); }
.extension-tab:hover, .extension-tab.active { color: var(--vscode-editor-foreground); }
.extension-tab.active { box-shadow: inset 0 -2px 0 var(--vscode-focusBorder); }
.extension-page { display: flex; align-items: flex-start; }
.extension-main { flex: 1; min-width: 0; }
.extension-side { flex: none; width: 240px; padding: 16px 26px 40px 14px; box-sizing: border-box; }
.extension-details.narrow .extension-page { flex-direction: column; }
.extension-details.narrow .extension-main { width: 100%; }
.extension-details.narrow .extension-side { width: 100%; padding: 0 26px 40px 26px; }
.extension-readme > .markdown-preview { overflow: visible; padding: 18px 26px 50px 26px; font-size: 14px; line-height: 1.6; }
.extension-empty { padding: 18px 26px; color: var(--vscode-descriptionForeground); }
.extension-side-title { margin: 14px 0 6px 0; font-size: 14px; font-weight: 600; }
.extension-side-title:first-child { margin-top: 0; }
.extension-fact { padding: 3px 0; }
.extension-fact-title { font-size: 11px; color: var(--vscode-descriptionForeground); }
.extension-fact-value { overflow-wrap: anywhere; user-select: text; cursor: text; }
.extension-link { display: block; padding: 2px 0; cursor: pointer; color: var(--vscode-textLink-foreground); }
.extension-link:hover { text-decoration: underline; }
.extension-features { padding: 4px 26px 50px 26px; }
.extension-feature { padding-top: 14px; }
.extension-feature-title { margin: 0 0 6px 0; font-size: 14px; font-weight: 600; }
.extension-feature-note { margin-bottom: 6px; color: var(--vscode-descriptionForeground); }
.extension-feature-row { display: flex; padding: 4px 0; border-top: 1px solid var(--vscode-panel-border, rgba(128,128,128,0.2)); }
.extension-feature-name { flex: 0 0 42%; min-width: 0; padding-right: 14px; box-sizing: border-box; overflow-wrap: anywhere; user-select: text; cursor: text; }
.extension-feature-name.code { font-family: var(--monaco-monospace-font); font-size: 12px; }
.extension-feature-text { flex: 1; min-width: 0; overflow-wrap: anywhere; color: var(--vscode-descriptionForeground); user-select: text; cursor: text; }
`

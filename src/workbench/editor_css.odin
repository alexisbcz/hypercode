// The looks of the editor area. Condensed from vscode/src/vs/workbench/browser/parts/editor/media/*.css (MIT).
package workbench

import "hc:base_ui"

@(init, private = "file")
register :: proc "contextless" () {
	base_ui.register_widget_css("~workbench-editor-grid", GRID_VIEW_CSS)
	base_ui.register_widget_css("~workbench-editor-area", AREA_CSS)
	base_ui.register_widget_css("~workbench-editor-tabs", TABS_CSS)
	base_ui.register_widget_css("~workbench-editor-panes", PANES_CSS)
}

@(private = "file")
AREA_CSS :: `
.part.editor { position: relative; overflow: hidden; background-color: var(--vscode-editorPane-background, var(--vscode-editor-background)); }
.editor-group-container {
	position: relative; display: flex; flex-direction: column; box-sizing: border-box; overflow: hidden;
	background-color: var(--vscode-editor-background);
}
.editor-group-container.empty { opacity: 0.5; background-color: var(--vscode-editorGroup-emptyBackground, transparent); }
.editor-group-container.empty.active { opacity: 1; }
.part.editor .editor-group-container.empty:focus { outline: none; }
.part.editor.several-groups .editor-group-container.empty.active:focus { outline: 1px solid var(--vscode-editorGroup-focusedEmptyBorder); outline-offset: -2px; }
.editor-group-container.empty > .title { visibility: hidden; }
.editor-group-container > .title { position: relative; flex: none; box-sizing: border-box; overflow: hidden; }
.editor-group-container > .editor-container { position: relative; flex: none; width: 100%; overflow: hidden; }
.editor-group-container > .monaco-progress-container { position: absolute; top: 0; left: 0; z-index: 12; }

.editor-group-watermark { display: none; }
.editor-group-container.empty > .editor-container > .editor-group-watermark {
	display: flex; flex-direction: column; align-items: center; justify-content: center;
	width: 100%; max-width: 320px; height: 100%; margin: auto; box-sizing: border-box; padding: 0 24px;
}
.editor-group-watermark .watermark-container { display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 24px; width: 100%; }
.editor-group-watermark .letterpress { display: none; }
.editor-group-watermark .shortcuts { width: 100%; }
.editor-group-watermark.max-height-478px .shortcuts { font-size: 12px; }
.editor-group-watermark .watermark-box { display: flex; flex-direction: column; gap: 4px; }
.editor-group-watermark dl { display: flex; align-items: center; gap: 8px; min-height: 28px; margin: 0; padding: 0 8px; }
.editor-group-watermark dt { flex: 1 1 auto; min-width: 0; margin: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; color: var(--vscode-descriptionForeground); }
.editor-group-watermark dd { flex: none; margin: 0; }
.editor-group-watermark .watermark-keybinding { color: var(--vscode-descriptionForeground); }

.editor-placeholder { position: absolute; inset: 0; box-sizing: border-box; padding: 0 16px; outline: none !important; background-color: var(--vscode-editor-background); }
.editor-placeholder-container { display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 10px; height: 100%; }
.editor-placeholder-icon-container .codicon[class*='codicon-'] { font-size: 48px; }
.editor-placeholder-icon-container .codicon-error { color: var(--vscode-editorError-foreground); }
.editor-placeholder-icon-container .codicon-warning { color: var(--vscode-editorWarning-foreground); }
.editor-placeholder-icon-container .codicon-info { color: var(--vscode-editorInfo-foreground); }
.editor-placeholder-label-container { max-width: 450px; font-size: 14px; line-height: 1.4; text-align: center; word-break: break-word; user-select: text; }
.editor-placeholder-buttons-container { display: flex; flex-wrap: wrap; justify-content: center; }
.editor-placeholder-buttons-container > .monaco-button {
	width: fit-content; margin: 4px 5px; padding: 4px 12px; border: 1px solid var(--vscode-button-border, transparent); outline-offset: 2px;
	color: var(--vscode-button-foreground); background-color: var(--vscode-button-background);
}
.editor-placeholder-buttons-container > .monaco-button:hover { background-color: var(--vscode-button-hoverBackground); }
.editor-placeholder-buttons-container > .monaco-button.secondary { color: var(--vscode-button-secondaryForeground); background-color: var(--vscode-button-secondaryBackground); }
.editor-placeholder-buttons-container > .monaco-button.secondary:hover { background-color: var(--vscode-button-secondaryHoverBackground); }

.editor-group-overlay-indicator {
	position: absolute; z-index: 10000; box-sizing: border-box; pointer-events: none;
	background-color: var(--vscode-editorGroup-dropBackground); outline: 2px dashed var(--vscode-contrastActiveBorder, transparent); outline-offset: -2px;
}
.monaco-workbench.monaco-enable-motion .editor-group-overlay-indicator { transition: top 70ms ease-out, left 70ms ease-out, width 70ms ease-out, height 70ms ease-out; }

.breadcrumbs-below-tabs { flex: none; height: 22px; overflow: hidden; background-color: var(--vscode-breadcrumb-background); }
.breadcrumbs-below-tabs .monaco-breadcrumb-item { color: var(--vscode-breadcrumb-foreground); }
.breadcrumbs-below-tabs .monaco-breadcrumb-item:first-of-type { padding-left: 12px; }
.breadcrumbs-below-tabs .monaco-breadcrumb-item:last-child .codicon-breadcrumb-separator { display: none; }
.breadcrumbs-below-tabs .monaco-breadcrumb-item.focused .breadcrumb-name,
.breadcrumbs-below-tabs .monaco-breadcrumb-item.selected .breadcrumb-name { text-decoration-line: underline; }
.workbench-breadcrumb .editor-file-icon { flex: none; width: 16px; height: 16px; margin-right: 4px; }
.workbench-breadcrumb .codicon[class*='codicon-symbol-'] { flex: none; margin-right: 4px; }
.workbench-breadcrumb .breadcrumb-name { line-height: 22px; white-space: nowrap; }
`

// Sizes: 38px and 80px for small pinned tabs are also in editor_tabs.odin.
@(private = "file")
TABS_CSS :: `
.tabs-and-actions-container { position: relative; display: flex; width: 100%; min-height: var(--editor-group-tab-height); background-color: var(--vscode-editorGroupHeader-tabsBackground); }
.tabs-and-actions-container.single { background-color: var(--vscode-editorGroupHeader-noTabsBackground); }
.tabs-and-actions-container::after {
	content: ''; position: absolute; bottom: 0; left: 0; z-index: 9; width: 100%; height: 1px; pointer-events: none;
	background-color: var(--vscode-surface-border, var(--vscode-editorGroupHeader-tabsBorder, transparent));
}
.tabs-container { display: flex; flex: 1 1 0; min-width: 0; height: var(--editor-group-tab-height); overflow-x: scroll; overflow-y: hidden; scrollbar-width: none; }
.tabs-container::-webkit-scrollbar { display: none; }
.wrapping > .tabs-container { flex-wrap: wrap; height: auto; overflow: hidden; }

.tabs-container > .tab {
	position: relative; display: flex; flex: 0 0 auto; box-sizing: border-box; width: max-content; min-width: 120px; max-width: 400px;
	height: var(--editor-group-tab-height); padding-left: 10px; cursor: pointer; white-space: nowrap; outline-offset: -2px;
	border-right: 1px solid transparent;
	color: var(--vscode-tab-unfocusedInactiveForeground); background-color: var(--vscode-tab-unfocusedInactiveBackground);
}
.tabs-container > .tab:hover { color: var(--vscode-tab-unfocusedHoverForeground, var(--vscode-tab-unfocusedInactiveForeground)); background-color: var(--vscode-tab-unfocusedHoverBackground, var(--vscode-tab-unfocusedInactiveBackground)); }
.tabs-container > .tab.active { color: var(--vscode-tab-unfocusedActiveForeground); background-color: var(--vscode-tab-unfocusedActiveBackground); }
.editor-group-container.active .tabs-container > .tab { color: var(--vscode-tab-inactiveForeground); background-color: var(--vscode-tab-inactiveBackground); }
.editor-group-container.active .tabs-container > .tab:hover { color: var(--vscode-tab-hoverForeground, var(--vscode-tab-inactiveForeground)); background-color: var(--vscode-tab-hoverBackground, var(--vscode-tab-inactiveBackground)); }
.editor-group-container.active .tabs-container > .tab.active { color: var(--vscode-tab-activeForeground); background-color: var(--vscode-tab-activeBackground); }
.tabs-container > .tab:not(.active) + .tab:not(.active):not(.first-loose) { background-image: linear-gradient(var(--vscode-tab-border, transparent), var(--vscode-tab-border, transparent)); background-size: 1px 16px; background-position: 0 50%; background-repeat: no-repeat; }
.tabs-container > .tab.active { z-index: 10; border-radius: 7px 7px 0 0; }
.tabs-container > .tab.active:first-child { border-top-left-radius: 0; }
.tabs-container > .tab.menu-open:not(.active) { outline: 1px solid var(--vscode-focusBorder); outline-offset: -1px; }
.tabs-container > .tab.first-loose { border-left: 1px solid var(--vscode-tab-lastPinnedBorder, transparent); }
.tabs-container > .tab.active + .tab.first-loose { border-left-color: transparent; }

.sizing-shrink > .tabs-container > .tab { flex: 1 1 0; min-width: 80px; max-width: fit-content; }
.sizing-fixed > .tabs-container > .tab { flex: 1 1 0; min-width: var(--tab-min-width); max-width: var(--tab-max-width); }
.sizing-shrink > .tabs-container > .tab, .sizing-fixed > .tabs-container > .tab { padding-left: 5px; }
.pinned-compact > .tabs-container > .tab.sticky { flex: 0 0 38px; width: 38px; min-width: 38px; max-width: 38px; padding-left: 0; position: sticky; z-index: 8; }
.pinned-shrink > .tabs-container > .tab.sticky { flex: 0 0 80px; width: 80px; min-width: 80px; max-width: 80px; position: sticky; z-index: 8; }
.wrapping > .tabs-container > .tab.sticky { position: relative; left: 0 !important; }
.single > .tabs-container > .tab { flex: 1 1 auto; max-width: none; min-width: 0; border-right: 0; background-color: transparent !important; }

.tab > .tab-border-top-container, .tab > .tab-border-bottom-container { position: absolute; left: 0; z-index: 6; width: 100%; height: 1px; pointer-events: none; }
.tab > .tab-border-top-container { top: 0; }
.tab > .tab-border-bottom-container { bottom: 0; z-index: 10; }
/* The active tab and the editor below are one sheet; its upper line is that of the card or the group */
.tabs-container > .tab.active > .tab-border-bottom-container { top: -1px; left: -1px; bottom: 0; width: calc(100% + 2px); height: auto; box-sizing: border-box; border: 1px solid var(--vscode-surface-border, var(--vscode-editorGroupHeader-tabsBorder, transparent)); border-bottom: none; border-radius: 8px 8px 0 0; }
.tabs-container > .tab.active:first-child > .tab-border-bottom-container { border-left-color: transparent; border-top-left-radius: 0; }
.tabs-container > .tab:not(.active):hover > .tab-border-bottom-container { background-color: var(--vscode-tab-unfocusedHoverBorder, transparent); }
.editor-group-container.active .tabs-container > .tab:not(.active):hover > .tab-border-bottom-container { background-color: var(--vscode-tab-hoverBorder, transparent); }
.highlight-modified > .tabs-container > .tab.dirty > .tab-border-top-container { height: 2px; background-color: var(--vscode-tab-unfocusedInactiveModifiedBorder, transparent); }
.highlight-modified > .tabs-container > .tab.active.dirty > .tab-border-top-container { background-color: var(--vscode-tab-unfocusedActiveModifiedBorder, transparent); }
.editor-group-container.active .highlight-modified > .tabs-container > .tab.dirty > .tab-border-top-container { background-color: var(--vscode-tab-inactiveModifiedBorder, transparent); }
.editor-group-container.active .highlight-modified > .tabs-container > .tab.active.dirty > .tab-border-top-container { background-color: var(--vscode-tab-activeModifiedBorder, transparent); }
.single > .tabs-container > .tab > .tab-border-top-container, .single > .tabs-container > .tab > .tab-border-bottom-container { display: none; }

.tab.drop-target-left::before, .tab.drop-target-right::before {
	content: ''; position: absolute; top: 0; z-index: 11; width: 1px; height: 100%; pointer-events: none; background-color: var(--vscode-tab-dragAndDropBorder);
}
.tab.drop-target-left::before { left: 0; }
.tab.drop-target-right::before { right: 0; }

.tab > .tab-label { display: flex; flex: 1 1 auto; align-items: center; min-width: 0; overflow: hidden; line-height: var(--editor-group-tab-height); }
.tab-label > .hidden { display: none; }
.tab-label > .editor-file-icon { flex: none; width: 16px; height: 16px; margin-right: 6px; }
.tab-label > .tab-codicon { flex: none; margin-right: 6px; }
.tab-label > .tab-name { flex: 0 1 auto; min-width: 0; overflow: hidden; text-overflow: ellipsis; }
.tab-label > .tab-description { flex: 0 1000 auto; min-width: 0; margin-left: 0.5em; overflow: hidden; text-overflow: ellipsis; font-size: 0.9em; opacity: 0.7; }
.tab.italic .tab-name, .tab.italic .tab-description { font-style: italic; }
.tab.deleted .tab-name, .tab.deleted .tab-description { text-decoration-line: line-through; color: var(--vscode-list-deemphasizedForeground); }
.no-icons > .tabs-container .editor-file-icon, .no-icons > .tabs-container .tab-codicon { display: none; }
.pinned-compact > .tabs-container > .tab.sticky .tab-label { justify-content: center; }
.pinned-compact:not(.no-icons) > .tabs-container > .tab.sticky .tab-name, .pinned-compact > .tabs-container > .tab.sticky .tab-description { display: none; }
.pinned-compact > .tabs-container > .tab.sticky .editor-file-icon, .pinned-compact > .tabs-container > .tab.sticky .tab-codicon { margin-right: 0; }

.tab > .tab-actions { display: flex; flex: none; align-items: center; justify-content: center; width: 28px; }
.tab-actions > .action-label { display: flex; align-items: center; justify-content: center; box-sizing: border-box; width: 20px; height: 20px; padding: 2px; border-radius: 5px; color: inherit; opacity: 0; }
.tab-actions > .action-label:hover { background-color: var(--vscode-toolbar-hoverBackground); outline: 1px dashed var(--vscode-toolbar-hoverOutline, transparent); outline-offset: -1px; }
.tab.active .action-label, .tab:hover .action-label, .tab.dirty .action-label, .tab.sticky .action-label, .tab .action-label:focus { opacity: 1; }
.editor-group-container.inactive .tab.active:not(:hover):not(.dirty):not(.sticky) .action-label { opacity: 0.5; }
.tabs-container > .tab.dirty:not(:hover) .action-label.codicon-close::before { content: "\ea71"; }
.tabs-container > .tab.dirty:not(:hover) .action-label.codicon-pinned::before { content: "\ebb2"; }
.no-close > .tabs-container > .tab:not(.sticky):not(.dirty) .tab-actions { width: 10px; }
.no-close > .tabs-container > .tab:not(.sticky):not(.dirty) .action-label { display: none; }
.no-close > .tabs-container > .tab:not(.sticky) .action-label, .no-unpin > .tabs-container > .tab.sticky .action-label { pointer-events: none; }
.no-unpin > .tabs-container > .tab.sticky:not(.dirty) .tab-actions { width: 10px; }
.no-unpin > .tabs-container > .tab.sticky:not(.dirty) .action-label { display: none; }
.pinned-compact > .tabs-container > .tab.sticky .tab-actions { display: none; }
.pinned-compact.highlight-modified > .tabs-container > .tab.sticky.dirty .tab-label { opacity: 1; }
.pinned-compact:not(.highlight-modified) > .tabs-container > .tab.sticky.dirty::after { content: ''; position: absolute; top: 5px; right: 5px; width: 6px; height: 6px; border-radius: 3px; background-color: currentColor; pointer-events: none; }
.actions-left > .tabs-container > .tab { flex-direction: row-reverse; padding-left: 0; padding-right: 10px; }
.pinned-compact.actions-left > .tabs-container > .tab.sticky { padding-right: 0; }

.tabs-and-actions-container > .editor-actions { display: flex; flex: none; align-items: center; height: var(--editor-group-tab-height); padding: 0 8px 0 4px; }
.editor-actions .action-item { margin-right: 4px; }
.wrapping > .editor-actions { align-self: flex-end; }
.no-actions > .editor-actions { display: none; }
.editor-group-container:not(.active) .tabs-and-actions-container:not(.always-actions) > .editor-actions { visibility: hidden; }
`

@(private = "file")
PANES_CSS :: `
.text-editor-container { width: 100%; height: 100%; overflow: hidden; }
.text-diff-editor { position: relative; box-sizing: border-box; overflow: auto; outline: none !important; background-color: var(--vscode-editor-background); }
.text-diff-editor-message { padding: 12px 16px; color: var(--vscode-descriptionForeground); }
.text-diff-editor-content { position: relative; min-height: 100%; user-select: text; }
.image-preview {
	position: relative; display: flex; box-sizing: border-box; overflow: auto; outline: none !important; cursor: zoom-in;
	background-color: var(--vscode-editor-background);
}
.image-preview-picture {
	display: block; flex: none; margin: auto;
	background-color: rgb(230, 230, 230);
	background-image: linear-gradient(45deg, rgb(203, 203, 203) 25%, transparent 25%, transparent 75%, rgb(203, 203, 203) 75%), linear-gradient(45deg, rgb(203, 203, 203) 25%, transparent 25%, transparent 75%, rgb(203, 203, 203) 75%);
	background-size: 20px 20px; background-position: 0 0, 10px 10px;
}
.image-preview-picture.pixelated { image-rendering: pixelated; }
.monaco-workbench.vs-dark .image-preview-picture {
	background-color: rgb(20, 20, 20);
	background-image: linear-gradient(45deg, rgb(45, 45, 45) 25%, transparent 25%, transparent 75%, rgb(45, 45, 45) 75%), linear-gradient(45deg, rgb(45, 45, 45) 25%, transparent 25%, transparent 75%, rgb(45, 45, 45) 75%);
}
.image-preview-info {
	position: absolute; right: 12px; bottom: 12px; padding: 2px 8px; border-radius: 4px; pointer-events: none; font-size: 12px;
	color: var(--vscode-editorWidget-foreground); background-color: var(--vscode-editorWidget-background); border: 1px solid var(--vscode-editorWidget-border, transparent);
}
`

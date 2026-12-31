// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/scm/browser/media/{scm,dirtydiffDecorator}.css (MIT)
package wb_scm

import "hc:base_ui"

@(init, private = "file")
register_css :: proc "contextless" () {base_ui.register_widget_css("~workbench-scm", CSS)}

@(private = "file")
CSS :: `
.scm-view { display: flex; flex-direction: column; width: 100%; height: 100%; }
.scm-repository { display: flex; align-items: center; flex: none; height: 22px; margin: 2px 12px 0 12px; padding: 0 4px; border-radius: 3px; cursor: pointer; }
.scm-repository:hover { background-color: var(--vscode-list-hoverBackground); }
.scm-repository-name { flex: 1; margin: 0 4px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.scm-input { flex: none; padding: 5px 12px 0 12px; }
.scm-input .monaco-inputbox { width: 100%; }
.scm-hint { font-size: 11px; line-height: 16px; color: var(--vscode-descriptionForeground); }
.scm-hint:empty { display: none; }
.scm-hint.warning { color: var(--vscode-editorWarning-foreground); }
.scm-buttons { display: flex; flex: none; padding: 5px 12px 5px 12px; }
.scm-buttons .monaco-button { min-width: 0; overflow: hidden; }
.scm-buttons .monaco-button:first-child { flex: 1; border-top-right-radius: 0; border-bottom-right-radius: 0; }
.scm-buttons .monaco-button.scm-more { flex: none; width: 24px; padding: 4px 0; margin-left: 1px; border-top-left-radius: 0; border-bottom-left-radius: 0; }
.scm-notice { flex: none; margin: 0 12px 5px 12px; padding: 4px 8px; border-radius: 3px; background-color: var(--vscode-textBlockQuote-background); color: var(--vscode-descriptionForeground); overflow-wrap: anywhere; }
.scm-tree { flex: 1; min-height: 0; overflow: hidden; }
.scm-history { width: 100%; height: 100%; overflow: hidden; }

.scm-repositories { width: 100%; height: 100%; overflow-y: auto; }
.scm-repositories-row { display: flex; align-items: center; height: 22px; padding: 0 12px 0 20px; cursor: pointer; white-space: nowrap; outline-offset: -1px; }
.scm-repositories-row:hover { background-color: var(--vscode-list-hoverBackground); }
.scm-repositories-row.selected { background-color: var(--vscode-list-inactiveSelectionBackground); color: var(--vscode-list-inactiveSelectionForeground); }
.scm-repositories-row:focus { background-color: var(--vscode-list-activeSelectionBackground); color: var(--vscode-list-activeSelectionForeground); outline: none; }
.scm-repositories-name { flex: 1 1 auto; margin-left: 6px; overflow: hidden; text-overflow: ellipsis; }
.scm-repositories-branch { flex: 0 1 auto; margin-left: 8px; overflow: hidden; text-overflow: ellipsis; opacity: 0.7; }
.scm-repositories-count { flex: none; min-width: 18px; margin-left: 8px; padding: 2px 6px; border-radius: 11px; box-sizing: border-box; font-size: 11px; line-height: 14px; text-align: center; background-color: var(--vscode-badge-background); color: var(--vscode-badge-foreground); }

.scm-review { display: flex; flex-direction: column; box-sizing: border-box; background-color: var(--vscode-editor-background); }
.scm-review-toolbar { display: flex; align-items: center; flex: none; height: 35px; padding: 0 12px; box-sizing: border-box; border-bottom: 1px solid var(--vscode-editorGroup-border); }
.scm-review-summary { flex: 1; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; color: var(--vscode-descriptionForeground); }
.scm-review-button { display: inline-flex; align-items: center; justify-content: center; flex: none; min-width: 16px; height: 16px; margin-left: 4px; padding: 3px; border-radius: 5px; cursor: pointer; color: var(--vscode-icon-foreground); }
.scm-review-button:hover { background-color: var(--vscode-toolbar-hoverBackground); }
.scm-review-button:focus-visible { outline: 1px solid var(--vscode-focusBorder); }
.scm-review-button.with-text { padding: 3px 6px; font-size: 12px; }
.scm-review-label { margin-left: 4px; white-space: nowrap; }
.scm-review-header { display: inline-flex; align-items: center; }
.scm-review-facts { margin-right: 6px; font-size: 11px; color: var(--vscode-descriptionForeground); }
.scm-review-hunk { display: flex; align-items: center; height: 24px; padding: 0 8px; font-family: var(--monaco-font); }
.scm-review-notice { flex: none; padding: 12px 16px; color: var(--vscode-descriptionForeground); }
.scm-review-message { flex: none; max-height: 30%; padding: 10px 16px; box-sizing: border-box; overflow-y: auto; user-select: text; border-bottom: 1px solid var(--vscode-editorGroup-border); }
.scm-commit-subject { font-weight: 600; }
.scm-commit-facts { margin-top: 2px; font-size: 12px; color: var(--vscode-descriptionForeground); }
.scm-commit-body { margin-top: 8px; white-space: pre-wrap; overflow-wrap: anywhere; }
.scm-review-files { position: relative; flex: 1; min-height: 0; overflow: auto; outline: none; user-select: text; }

.scm-quick-diff { overflow: auto; user-select: text; }
.monaco-editor .scm-bar { box-sizing: border-box; margin-left: 5px; cursor: pointer; z-index: 5; }
.monaco-editor .scm-bar-added { border-left: 3px solid var(--vscode-editorGutter-addedBackground); }
.monaco-editor .scm-bar-modified { border-left: 3px solid var(--vscode-editorGutter-modifiedBackground); }
.monaco-editor .scm-bar-deleted::after { content: ''; position: absolute; bottom: -4px; left: 0; width: 0; height: 0; box-sizing: border-box; border-top: 4px solid transparent; border-bottom: 4px solid transparent; border-left: 4px solid var(--vscode-editorGutter-deletedBackground); }
.monaco-editor .scm-bar-above::after { top: -4px; bottom: auto; }
.monaco-editor .scm-blame-annotation { margin-left: 3em; font-style: italic; color: var(--vscode-git-blame-editorDecorationForeground); }
`

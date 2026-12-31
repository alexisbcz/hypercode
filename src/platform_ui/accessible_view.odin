// Ported from vscode/src/vs/platform/accessibility/browser/accessibleView.ts and accessibleViewRegistry.ts (MIT)
package platform_ui

import "hc:base"
import "hc:base_ui"
import "hc:platform"

// AccessibleViewProviderId. Other layers use ids of their own.
ACCESSIBLE_VIEW_TERMINAL :: "terminal"
ACCESSIBLE_VIEW_TERMINAL_HELP :: "terminal-help"
ACCESSIBLE_VIEW_DIFF_EDITOR :: "diffEditor"
ACCESSIBLE_VIEW_MULTI_DIFF_EDITOR_FILE_LIST :: "multiDiffEditorFileList"
ACCESSIBLE_VIEW_MERGE_EDITOR :: "mergeEditor"
ACCESSIBLE_VIEW_INLINE_COMPLETIONS :: "inlineCompletions"
ACCESSIBLE_VIEW_KEYBINDINGS_EDITOR :: "keybindingsEditor"
ACCESSIBLE_VIEW_EDITOR :: "editor"
ACCESSIBLE_VIEW_HOVER :: "hover"
ACCESSIBLE_VIEW_NOTIFICATION :: "notification"
ACCESSIBLE_VIEW_EMPTY_EDITOR_HINT :: "emptyEditorHint"
ACCESSIBLE_VIEW_COMMENTS :: "comments"
ACCESSIBLE_VIEW_COMMENT_THREAD :: "commentThread"
ACCESSIBLE_VIEW_REPL :: "repl"
ACCESSIBLE_VIEW_REPL_HELP :: "replHelp"
ACCESSIBLE_VIEW_RUN_AND_DEBUG :: "runAndDebug"
ACCESSIBLE_VIEW_SOURCE_CONTROL :: "scm"
ACCESSIBLE_VIEW_EDITOR_FIND_HELP :: "editorFindHelp"
ACCESSIBLE_VIEW_SEARCH_HELP :: "searchHelp"
ACCESSIBLE_VIEW_TERMINAL_FIND_HELP :: "terminalFindHelp"
ACCESSIBLE_VIEW_OUTPUT_FIND_HELP :: "outputFindHelp"
ACCESSIBLE_VIEW_PROBLEMS_FILTER_HELP :: "problemsFilterHelp"

Accessible_View_Type :: enum u8 {
	Help,
	View,
}

Accessible_View_Navigation_Type :: enum u8 {
	Previous,
	Next,
}

Accessible_View_Position :: enum u8 {
	Top,
	Bottom, // the cursor is on the bottom line
	Initial_Bottom, // first on the bottom line, and there again when the content changes
	Initial_Bottom_Preserve, // first on the bottom line; keeps its position when the content changes
}

Accessible_View_Options :: struct {
	read_more_url:     string,
	language:          string, // default: Markdown
	untrusted_content: bool, // not written by this application: links in it cannot be opened
	type:              Accessible_View_Type,
	position:          Accessible_View_Position,
	custom_help:       proc(data: rawptr) -> string, // instead of the default help dialog
	id:                string, // for providers that want to be shown again
	// Commands without and with keybindings, to offer in a quick pick
	configure_keybinding_items:  []^Quick_Pick_Item,
	configured_keybinding_items: []^Quick_Pick_Item,
}

Accessible_View_Symbol :: struct {
	label:             string,
	aria_label:        string,
	markdown_to_parse: string,
	first_list_item:   string,
	line_number:       Maybe(int),
	end_line_number:   Maybe(int),
}

// AccessibleContentProvider, and ExtensionContentProvider when there is no verbosity setting. `data` goes to every callback, also to
// the one of the options. Everything but provide_content and on_close is optional. The view that shows a provider calls `dispose` when it
// closes. Returned strings may use the temp allocator.
Accessible_Content_Provider :: struct {
	data:                             rawptr,
	id:                               string,
	options:                          Accessible_View_Options,
	verbosity_setting_key:            string,
	provide_content:                  proc(data: rawptr) -> string,
	on_close:                         proc(data: rawptr),
	on_open:                          proc(data: rawptr) -> base.Disposable, // the result is disposed when this showing ends
	actions:                          []^base.Action,
	provide_next_content:             proc(data: rawptr) -> Maybe(string),
	provide_previous_content:         proc(data: rawptr) -> Maybe(string),
	on_did_change_content:            ^base.Emitter(struct{}),
	on_key_down:                      proc(data: rawptr, e: ^base_ui.Standard_Keyboard_Event),
	get_symbols:                      proc(data: rawptr) -> []Accessible_View_Symbol, // default for Markdown: its headings and lists
	on_did_request_clear_last_provider: ^base.Emitter(string),
	dispose:                          proc(data: rawptr),
}

Accessible_View_Text_Position :: struct {
	line_number, column: int, // from 1
}

Code_Block_Action_Context :: struct {
	code:             string,
	language_id:      string,
	code_block_index: int,
	element:          rawptr,
}

// Interface, implemented by the layer that has an editor to show the content in. Find it with
// platform.services_get(services, Accessible_View_Service).
Accessible_View_Service :: struct {
	data:                      rawptr,
	show:                      proc(data: rawptr, provider: Accessible_Content_Provider, position: Maybe(Accessible_View_Text_Position)),
	show_last_provider:        proc(data: rawptr, id: string),
	show_accessible_view_help: proc(data: rawptr),
	next:                      proc(data: rawptr),
	previous:                  proc(data: rawptr),
	navigate_to_code_block:    proc(data: rawptr, type: Accessible_View_Navigation_Type),
	go_to_symbol:              proc(data: rawptr),
	disable_hint:              proc(data: rawptr),
	get_position:              proc(data: rawptr, id: string) -> Maybe(Accessible_View_Text_Position),
	set_position:              proc(data: rawptr, position: Accessible_View_Text_Position, reveal, select: bool),
	get_last_position:         proc(data: rawptr) -> Maybe(Accessible_View_Text_Position),
	get_open_aria_hint:        proc(data: rawptr, verbosity_setting_key: string) -> string, // "" when the setting is off; temp allocator
	get_code_block_context:    proc(data: rawptr) -> Maybe(Code_Block_Action_Context),
	configure_keybindings:     proc(data: rawptr, unassigned: bool),
	open_help_link:            proc(data: rawptr),
}

// #region Registry

Accessible_View_Implementation :: struct {
	data:         rawptr,
	type:         Accessible_View_Type,
	priority:     int,
	name:         string, // static
	get_provider: proc(data: rawptr, services: ^platform.Services) -> (provider: Accessible_Content_Provider, ok: bool),
	when_:        ^platform.Context_Key_Expression,
}

@(private = "file")
views: [dynamic]Accessible_View_Implementation
@(private = "file")
view_ids: [dynamic]int
@(private = "file")
next_view_id: int

register_accessible_view :: proc(implementation: Accessible_View_Implementation) -> base.Disposable {
	if views.allocator.procedure == nil do views.allocator, view_ids.allocator = heap(), heap()
	next_view_id += 1
	append(&views, implementation)
	append(&view_ids, next_view_id)
	return base.to_disposable(rawptr(uintptr(next_view_id)), proc(data: rawptr) {
		for id, i in view_ids do if id == int(uintptr(data)) {
			ordered_remove(&views, i)
			ordered_remove(&view_ids, i)
			if len(views) == 0 {
				delete(views)
				delete(view_ids)
				views, view_ids = {}, {}
			}
			return
		}
	})
}

// In the order of registration. Borrowed until the next change.
get_accessible_view_implementations :: proc() -> []Accessible_View_Implementation {return views[:]}

// #endregion

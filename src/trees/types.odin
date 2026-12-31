// Ported from pierrecomputer/pierre/packages/trees/src/model/publicTypes.ts (Apache-2.0)
//
// A virtualized tree: the explorer, and every other tree of the editor (search results, outline, references, SCM changes).
//
//   File_Tree_Controller  the model: rows, focus, selection, expansion, search, drag and drop, renaming, lazy loading
//   File_Tree_View        the retained `dom` nodes with recycled rows
//   File_Tree             both together, with styles, git status and options: what applications use
//
// Items are identified by path. A path that ends in '/' is a node with children, any other path is a leaf. In trees that do
// not show files the path is only a unique key: Row_Hooks.label supplies the text and File_Tree_Options.sort the order.
//
// Main thread only. Callbacks are structs with `data`, passed as the first argument. Strings in callbacks are borrowed for the
// duration of the call.
package trees

import "hc:base"
import "hc:dom"
import "hc:path_store"

Error :: base.Error
Node_Kind :: path_store.Node_Kind
Directory_Load_State :: path_store.Directory_Load_State
Collision_Strategy :: path_store.Collision_Strategy
Batch_Operation :: path_store.Operation
Batch_Operation_Type :: path_store.Operation_Type
Sort_Entry :: path_store.Compare_Entry
Sort_Comparator :: path_store.Path_Comparator
Prepared_Input :: path_store.Prepared_Input
Flattened_Segment :: path_store.Flattened_Segment

EXPAND_ALL :: path_store.EXPAND_ALL

Git_Status :: enum u8 {
	None, // no entry
	Added,
	Deleted,
	Ignored,
	Modified,
	Renamed,
	Untracked,
}

Git_Status_Entry :: struct {
	path:   string,
	status: Git_Status,
}

Git_Status_Patch :: struct {
	remove: []string,
	set:    []Git_Status_Entry,
}

Search_Mode :: enum u8 {
	Hide_Non_Matches,
	Expand_Matches,
	Collapse_Non_Matches,
}

// On blur, Close ends the search, Retain protects the initial query until the first interaction, and Keep leaves the filter
// active even after typing.
Search_Blur_Behavior :: enum u8 {
	Close,
	Retain,
	Keep,
}

Drop_Target_Kind :: enum u8 {
	Directory,
	Root,
}

// Empty strings stand for "none".
Drop_Target :: struct {
	kind:                   Drop_Target_Kind,
	directory_path:         string,
	flattened_segment_path: string,
	hovered_path:           string,
}

Drop_Context :: struct {
	dragged_paths: []string,
	target:        Drop_Target,
}

Drop_Operation :: enum u8 {
	Move,
	Batch,
}

Drop_Result :: struct {
	using ctx: Drop_Context,
	operation: Drop_Operation,
}

DEFAULT_OPEN_ON_DROP_DELAY :: 800.0

Drag_And_Drop_Config :: struct {
	data:               rawptr,
	can_drag:           proc(data: rawptr, paths: []string) -> bool, // optional
	can_drop:           proc(data: rawptr, event: Drop_Context) -> bool, // optional
	on_drop_complete:   proc(data: rawptr, event: Drop_Result), // optional
	on_drop_error:      proc(data: rawptr, message: string, event: Drop_Context), // optional
	open_on_drop_delay: Maybe(f64), // milliseconds before a closed folder opens under the pointer
	// Addition for the editor: fills the native drag data, so that rows can be dropped into other views and applications.
	on_drag_start:      proc(data: rawptr, transfer: ^dom.Data_Transfer, paths: []string), // optional
	// Additions: something from outside of the tree (files of the Finder, an editor tab) is over the tree or was dropped on it.
	can_drop_external:  proc(data: rawptr, transfer: ^dom.Data_Transfer, target: Drop_Target) -> bool, // nil = refuse
	on_drop_external:   proc(data: rawptr, transfer: ^dom.Data_Transfer, target: Drop_Target, copy: bool), // optional
}

Renaming_Item :: struct {
	is_folder: bool,
	path:      string, // without a trailing slash
	is_new:    bool, // addition: a new item that has no name yet
}

// The paths omit the trailing slash of directories.
Rename_Event :: struct {
	destination_path: string,
	is_folder:        bool,
	source_path:      string, // the placeholder of a new item
	is_new:           bool, // addition: the item was started with file_tree_controller_start_creating
}

Renaming_Config :: struct {
	data:       rawptr,
	can_rename: proc(data: rawptr, item: Renaming_Item) -> bool, // optional
	on_error:   proc(data: rawptr, message: string), // optional
	on_rename:  proc(data: rawptr, event: Rename_Event), // optional
	// Addition: checks the name while the user types. A non-empty result (borrowed) marks the input invalid, shows as its tooltip
	// and prevents the commit.
	validate:   proc(data: rawptr, item: Renaming_Item, value: string) -> string, // optional
}

Expanded_Change_Listener :: struct {
	data: rawptr,
	call: proc(data: rawptr, path: string, expanded: bool),
}

// `open` is false when the search has been closed.
Search_Change_Listener :: struct {
	data: rawptr,
	call: proc(data: rawptr, value: string, open: bool),
}

// Addition: the text that search looks at in place of the path. Return a borrowed string.
Search_Text_Provider :: struct {
	data: rawptr,
	call: proc(data: rawptr, path: string) -> string,
}

// All strings and slices are copied. Give `paths` or `prepared_input`; no paths at all make an empty tree.
Controller_Options :: struct {
	paths:                     []string,
	prepared_input:            ^Prepared_Input, // when `paths` is given too, both must describe the same list
	presorted:                 bool, // `paths` are already in tree order; this is checked
	flatten_empty_directories: Maybe(bool), // default true
	initial_expansion:         int, // directories up to this depth start open: 0 = all closed, EXPAND_ALL = all open
	initial_expanded_paths:    []string,
	root_order:                []string, // names of root entries that come first, in this order
	sort:                      Sort_Comparator, // default: directories first, then natural order. See sort_orders.odin
	drag_and_drop:             Maybe(Drag_And_Drop_Config), // nil = disabled
	renaming:                  Maybe(Renaming_Config), // nil = disabled
	search_mode:               Search_Mode,
	search_text:               Search_Text_Provider,
	initial_search_query:      Maybe(string),
	initial_selected_paths:    []string,
	unloaded_directories:      []string, // empty, known directories whose contents have not arrived yet
	on_expanded_change:        Expanded_Change_Listener, // individual changes outside of a non-empty search query
	on_search_change:          Search_Change_Listener,
}

Reset_Options :: struct {
	paths:                  []string,
	prepared_input:         ^Prepared_Input,
	unloaded_directories:   []string,
	// Replaces the expansion given at construction, e.g. when a preview becomes the full tree.
	initial_expanded_paths: Maybe([]string),
}

// One visible row. Everything in it belongs to the allocator it was requested with.
Visible_Row :: struct {
	load_state:         Directory_Load_State, // Loaded for files too
	ancestor_paths:     []string, // of the visible ancestor rows, outermost first
	depth:              int,
	flattened_segments: []Flattened_Segment, // empty unless is_flattened
	has_children:       bool,
	index:              int,
	is_focused:         bool,
	is_selected:        bool,
	is_expanded:        bool,
	is_flattened:       bool,
	kind:               Node_Kind,
	level:              int,
	name:               string,
	path:               string,
	pos_in_set:         int,
	set_size:           int,
}

Scroll_Offset :: enum u8 {
	Nearest,
	Top,
	Center,
}

Scroll_Request :: struct {
	id:            int,
	offset:        Scroll_Offset,
	visible_index: int,
}

Child_Page :: struct {
	paths:                []string, // canonical paths of direct children; directories end in a slash
	unloaded_directories: []string, // new directories in this page whose own children are unknown
}

// Resolve the loader's promise with this. Strings and slices are borrowed from the promise (destroy_value).
Child_Page_Result :: struct {
	using page:  Child_Page,
	next_cursor: Maybe(string), // nil on the final page; the next request receives this opaque cursor
}

// Returns a promise reference that the tree releases. `token` is cancelled when the result is no longer wanted.
Child_Loader :: struct {
	data: rawptr,
	call: proc(data: rawptr, directory: string, cursor: Maybe(string), token: base.Cancellation_Token) -> ^base.Promise(Child_Page_Result),
}

// Files and explicit empty directories, including the preview; and all files and directories without the root.
Compact_Listing :: path_store.Compact_Listing

// A chunk of a compact listing or of a path stream. `done` ends the stream; the other fields are then ignored.
Compact_Chunk :: struct {
	done: bool,
	data: []u8, // uncompressed preorder bytes, at most 256 KiB
}

Compact_Source :: struct {
	data: rawptr,
	// Called for one chunk at a time. Returns a promise reference that the tree releases.
	next: proc(data: rawptr, token: base.Cancellation_Token) -> ^base.Promise(Compact_Chunk),
}

Path_Chunk :: struct {
	done:  bool,
	paths: []string, // at most 4096 paths and 256 KiB
}

// Yields new canonical paths in the default tree order, also across chunks. `after` is the resume path or "".
Path_Source :: struct {
	data: rawptr,
	next: proc(data: rawptr, after: string, token: base.Cancellation_Token) -> ^base.Promise(Path_Chunk),
}

Path_Stream_Options :: struct {
	// Reserve space during this run for the final visible row count, including the prefix and visible folders. The model and
	// keyboard navigation still see only committed rows.
	estimated_visible_row_count: Maybe(int),
	after:                       string, // resume strictly after this existing path, such as the last path of a preview
}

Path_Stream_Status :: enum u8 {
	Complete,
	Cancelled,
	Error,
}

// Owned by the promise that delivers it.
Path_Stream_Result :: struct {
	status:    Path_Stream_Status,
	committed: int,
	last_path: string, // last committed path, or the supplied `after`
	message:   string, // of an error
}

// Rows of the view -----------------------------------------------------------------------------------------------------

Truncation_Priority :: enum u8 {
	End, // keep the extension
	Start,
}

// Shorten each folder equally, shorten parents first, or clip the whole path at the end.
Flattened_Truncation :: enum u8 {
	Per_Segment,
	Keep_Last,
	End,
}

// One `data-*` attribute of a row. A missing one is removed.
Row_Attribute :: struct {
	name:  string, // lowercase; "data-file-tree-", "data-icon-", "data-item-" and "data-truncate-" are reserved
	value: string,
}

Row_Decoration_Part :: struct {
	text:  string,
	color: string, // CSS color, "" = inherit
}

// All strings are copied when the row is updated.
Row_Decoration :: struct {
	text:         string,
	title:        string,
	leading_icon: Remapped_Icon, // before the text or the parts
	parts:        []Row_Decoration_Part, // shown in place of `text`, which remains the accessible string
	icon:         Remapped_Icon, // an icon in place of the text
}

// One trailing button of a row.
Row_Action :: struct {
	id:       string,
	label:    string, // tooltip and accessible name
	icon:     Remapped_Icon,
	disabled: bool,
}

// Why a row was activated.
Activation :: enum u8 {
	Click,
	Double_Click,
	Middle_Click,
	Enter,
}

Activation_Event :: struct {
	kind:                                 Activation,
	ctrl_key, shift_key, alt_key, meta_key: bool,
}

// Everything that a tree can customize per row. Called for rendered rows, including their sticky copies, whenever they change;
// keep them fast, and do not change or destroy the tree in them (only on_action and on_activate may). Results are borrowed until
// the next call of the same hook. Additions of Hypercode except `attributes` and
// `decoration`.
Row_Hooks :: struct {
	data:       rawptr,
	attributes: proc(data: rawptr, row: ^Visible_Row) -> []Row_Attribute,
	decoration: proc(data: rawptr, row: ^Visible_Row) -> (Row_Decoration, bool),
	// Text of the row in place of its name. ok = false keeps the name.
	label:      proc(data: rawptr, row: ^Visible_Row) -> (string, bool),
	// Muted text after the label.
	detail:     proc(data: rawptr, row: ^Visible_Row) -> string,
	// Ranges of the label in bytes that are emphasized, e.g. the matches of a filter.
	highlights: proc(data: rawptr, row: ^Visible_Row, label: string) -> [][2]int,
	tooltip:    proc(data: rawptr, row: ^Visible_Row) -> string,
	// Icon of the row; ok = false uses the icon configuration, a zero icon shows none.
	icon:       proc(data: rawptr, row: ^Visible_Row) -> (Remapped_Icon, bool),
	// Trailing buttons, shown while the row is hovered or focused.
	actions:    proc(data: rawptr, row: ^Visible_Row) -> []Row_Action,
	on_action:  proc(data: rawptr, row: ^Visible_Row, action_id: string, button: ^dom.Element),
	// Custom content in place of the label. `create` is called once per recycled row element and returns state for that element;
	// `update` fills it for a row and must reset whatever the last row left behind; `destroy` frees the state (the nodes in
	// `content` are freed by the tree). The three are set together. Return false from `update` to show the normal label.
	create:     proc(data: rawptr, content: ^dom.Element) -> rawptr,
	update:     proc(data: rawptr, state: rawptr, content: ^dom.Element, row: ^Visible_Row) -> bool,
	destroy:    proc(data: rawptr, state: rawptr),
	// The user opened a row: a click without modifiers, a double click, a middle click or Enter.
	on_activate: proc(data: rawptr, row: ^Visible_Row, event: Activation_Event),
}

Render_Options :: struct {
	aria_label:                    string, // of the tree; not copied
	rows:                          Row_Hooks,
	initial_visible_row_count:     Maybe(f64), // rows of the first frame, before the viewport can be measured
	item_height:                   Maybe(f64), // default: from the density
	overscan:                      Maybe(int), // rows outside of the viewport on each side; default 10
	sticky_folders:                bool,
	name_truncation_priority:      Truncation_Priority,
	flattened_segments_truncation: Flattened_Truncation,
	// Additions. Click and Space on a directory select it only; the chevron and the arrow keys toggle it.
	expand_on_chevron_only:        bool,
	single_selection:              bool, // Cmd, Shift and Select All do not extend the selection
}

// Labels ---------------------------------------------------------------------------------------------------------------

// Empty strings use the English default.
Labels :: struct {
	folder_loading:            string,
	folder_load_error:         string,
	search_placeholder:        string,
	search_aria_label:         string, // default: the supplied placeholder, else "Search files"
	context_menu_trigger:      string,
	rename_item:               string, // contains %s for the name
	git_status_titles:         [Git_Status]string,
	contains_git_status_title: string,
}

// Composition ----------------------------------------------------------------------------------------------------------

Context_Menu_Item :: struct {
	kind: Node_Kind,
	name: string,
	path: string,
}

Context_Menu_Trigger_Mode :: enum u8 {
	Right_Click,
	Button,
	Both,
}

Context_Menu_Button_Visibility :: enum u8 {
	When_Needed,
	Always,
}

// Valid until the menu closes.
Context_Menu_Open_Context :: struct {
	view:           ^File_Tree_View, // file_tree_view_close_context_menu, file_tree_view_restore_focus
	anchor_element: ^dom.Element,
	anchor_rect:    dom.Box, // in the viewport of the document; empty at the pointer after a right click
	token:          int, // for file_tree_view_close_context_menu, when closing is asynchronous
}

// Enabled when `render`, `on_open` or `on_close` is set, unless `enabled` says otherwise.
Context_Menu_Composition :: struct {
	data:              rawptr,
	enabled:           Maybe(bool),
	trigger_mode:      Maybe(Context_Menu_Trigger_Mode), // default Right_Click
	button_visibility: Context_Menu_Button_Visibility,
	on_open:           proc(data: rawptr, item: Context_Menu_Item, ctx: Context_Menu_Open_Context),
	on_close:          proc(data: rawptr),
	// Returns a detached element that the tree owns, or nil. Mark roots that are placed elsewhere in the document with
	// data-file-tree-context-menu-root="true", so that clicks in them do not count as outside clicks. To show a native menu,
	// open it in `on_open` and call file_tree_view_close_context_menu when it ends.
	render:            proc(data: rawptr, item: Context_Menu_Item, ctx: Context_Menu_Open_Context) -> ^dom.Element,
}

// `render` returns a detached element that the tree owns, or nil.
Header_Composition :: struct {
	data:   rawptr,
	html:   string,
	render: proc(data: rawptr, doc: ^dom.Document) -> ^dom.Element,
}

Composition_Options :: struct {
	context_menu: Context_Menu_Composition,
	header:       Header_Composition,
}

// Mutation events ------------------------------------------------------------------------------------------------------

Mutation_Type :: enum u8 {
	Add,
	Remove,
	Move,
	Reset,
	Batch,
}

// One struct for all types; the comments name the types that set a field. Borrowed for the duration of the call.
Mutation_Event :: struct {
	operation:           Mutation_Type,
	canonical_changed:   bool,
	projection_changed:  bool,
	visible_count_delta: int,
	path:                string, // Add, Remove
	recursive:           bool, // Remove
	from, to:            string, // Move
	path_count_after:    int, // Reset
	path_count_before:   int, // Reset
	used_prepared_input: bool, // Reset
	events:              []Mutation_Event, // Batch
}

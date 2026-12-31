// Ported from pierrecomputer/pierre/packages/path-store/src/public-types.ts (Apache-2.0)
//
// A Path_Store is a file tree built from canonical paths ("src/a.odin"; a trailing '/' marks an explicit directory). It
// answers "which rows are visible" for a virtual list without walking the whole tree.
//
// Upstream has two engines behind one API: a JavaScript one and a WebAssembly one with struct-of-arrays tables. This is the
// WebAssembly engine (packages/path-store-wat) with the host class around it. One engine serves presorted input and all edits.
//
// Ownership: results are allocated in the `allocator` argument. Names and paths inside them never point into the store.
// A store is not thread-safe, but it may be built on one thread and then handed to another.
package path_store

import "base:runtime"
import "hc:base"

Node_Id :: i32

ROOT_ID :: Node_Id(0)
NO_NODE :: Node_Id(-1)

Error :: base.Error

Compare_Entry :: struct {
	basename:     string,
	depth:        int,
	is_directory: bool,
	path:         string,
	segments:     []string,
}

// Returns < 0, 0 or > 0. The entries are borrowed for the duration of the call.
Path_Comparator :: struct {
	data: rawptr,
	call: proc(data: rawptr, left, right: ^Compare_Entry) -> int,
}

Options :: struct {
	flatten_empty_directories: Maybe(bool), // default true: a directory whose only child is a directory shares its row
	sort:                      Path_Comparator, // default: directories first, then natural order without case
}

EXPAND_ALL :: max(int)

// All strings are copied by path_store_create.
Create_Options :: struct {
	using options:          Options,
	initial_expansion:      int, // directories up to this depth start open: 0 = all closed, EXPAND_ALL = all open
	initial_expanded_paths: []string,
	paths:                  []string,
	presorted:              bool, // `paths` are already in tree order; this is checked
	prepared_input:         ^Prepared_Input, // used in place of `paths`; its order is trusted
	root_order:             []string, // names of root entries that come first, in this order
}

Node_Kind :: enum u8 {
	File,
	Directory,
}

Directory_Load_State :: enum u8 {
	Loaded,
	Unloaded,
	Loading,
	Error,
}

Child_Patch :: struct {
	known_child_count: Maybe(int),
	operations:        []Operation,
}

Load_Attempt :: struct {
	attempt_id: int,
	node_id:    Node_Id,
	reused:     bool,
}

Path_Info :: struct {
	depth: int,
	kind:  Node_Kind,
	path:  string, // allocated
}

// Owned by the caller: path_list_destroy.
Path_List :: struct {
	paths: []string,
	text:  []u8, // the bytes of all paths
}

Flattened_Segment :: struct {
	is_terminal: bool,
	name:        string,
	node_id:     Node_Id,
	path:        string,
}

Visible_Row :: struct {
	depth:              int,
	flattened_segments: []Flattened_Segment, // empty unless is_flattened
	has_children:       bool,
	id:                 Node_Id,
	is_expanded:        bool,
	is_flattened:       bool,
	is_loading:         bool,
	kind:               Node_Kind,
	load_state:         Directory_Load_State,
	name:               string,
	path:               string,
}

// Owned by the caller: visible_rows_destroy.
Visible_Rows :: struct {
	rows:     []Visible_Row,
	text:     []u8, // the bytes of all names and paths
	segments: []Flattened_Segment, // of all rows
}

Visible_Ancestor_Row :: struct {
	ancestor_paths:    []string,
	index:             int,
	pos_in_set:        int,
	row:               Visible_Row,
	set_size:          int,
	subtree_end_index: int,
}

// Owned by the caller: visible_row_context_destroy.
Visible_Row_Context :: struct {
	ancestor_paths:    []string,
	ancestor_rows:     []Visible_Ancestor_Row, // outermost first
	index:             int,
	pos_in_set:        int,
	row:               Visible_Row,
	set_size:          int,
	subtree_end_index: int,
	rows:              Visible_Rows, // backing memory of all rows
}

// All visible rows as parallel arrays. Owned by the caller: tree_projection_destroy.
Tree_Projection :: struct {
	list:             Path_List,
	parent_row_index: []i32, // -1 = the parent is the root
	pos_in_set:       []i32,
	set_size:         []i32,
	index_by_path:    map[string]i32, // built by tree_projection_index_of
	allocator:        runtime.Allocator,
}

Event_Type :: enum u8 {
	Add,
	Remove,
	Move,
	Expand,
	Collapse,
	Mark_Directory_Unloaded,
	Begin_Child_Load,
	Apply_Child_Patch,
	Complete_Child_Load,
	Fail_Child_Load,
	Cleanup,
	Batch,
}

// One struct for all event types; the comments name the types that set a field. Borrowed for the duration of the call.
Event :: struct {
	operation:             Event_Type,
	affected_ancestor_ids: []Node_Id,
	affected_node_ids:     []Node_Id,
	canonical_changed:     bool,
	projection_changed:    bool,
	visible_count_delta:   int,
	path:                  string, // all except Move, Cleanup and Batch
	from, to:              string, // Move
	recursive:             bool, // Remove
	attempt_id:            int, // the *_Child_* events
	reused:                bool, // Begin_Child_Load
	stale:                 bool, // Complete_Child_Load, Fail_Child_Load
	error_message:         Maybe(string), // Fail_Child_Load
	events:                []Event, // Batch: its events; Apply_Child_Patch: the child events
	cleanup:               Cleanup_Result, // Cleanup
}

Collision_Strategy :: enum u8 {
	Error,
	Replace,
	Skip,
}

Operation_Type :: enum u8 {
	Add,
	Remove,
	Move,
}

Operation :: struct {
	type:      Operation_Type,
	path:      string, // Add, Remove
	recursive: bool, // Remove
	from, to:  string, // Move
	collision: Collision_Strategy, // Move
}

Cleanup_Mode :: enum u8 {
	Stable, // keeps node ids
	Aggressive, // rebuilds dense tables; node ids change
}

Cleanup_Result :: struct {
	mode:                            Cleanup_Mode,
	ids_preserved:                   bool,
	active_node_count_before:        int,
	active_node_count_after:         int,
	load_info_entry_count_before:    int,
	load_info_entry_count_after:     int,
	segment_count_before:            int,
	segment_count_after:             int,
	total_node_slot_count_before:    int,
	total_node_slot_count_after:     int,
	reclaimed_load_info_entry_count: int,
	reclaimed_node_slot_count:       int,
	reclaimed_segment_count:         int,
}

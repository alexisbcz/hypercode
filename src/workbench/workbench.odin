// The shell of Hypercode: the types and the registration API that everything else builds on. See docs/WORKBENCH.md.
// Written for Hypercode; behaviour follows vscode/src/vs/workbench (MIT).
package workbench

import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:gfx"
import "hc:platform"
import "hc:platform_ui"

// ---------------------------------------------------------------------------------------------------------------------
// The window

// One per window. Everything that depends on the open folder hangs here; what all windows share is in `app`.
// Command handlers find it with workbench_of(services).
Workbench :: struct {
	id:              int, // of the window in this session, from 1
	app:             ^Application,
	window:          ^gfx.Window,
	doc:             ^dom.Document,
	container:       ^dom.Element, // .monaco-workbench, the parent of all parts and popups
	services:        ^platform.Services, // of this window; the file, theme and clipboard services are shared by all windows
	editor_services: Editor_Services,
	ui:              Ui_Services,
	workspace:       ^platform.Workspace, // owned; never nil. An empty window has no folders
	phase:           Lifecycle_Phase,

	// Parts
	layout:          ^Layout,
	title_bar:       ^Title_Bar,
	activity_bar:    ^Activity_Bar,
	views:           ^Views, // containers and views of the side bars and the panel
	status_bar:      ^Status_Bar,
	editors:         Editor_Area, // the editor groups, filled by the registered Editor_Area_Factory

	// Services of the shell; feature packages use the procedures of their files
	notifications:   ^Notifications,
	dialogs:         ^Dialogs,
	progress:        ^Progress_Center,
	workspace_info:  ^Workspace_Info,
	trust:           ^Trust,
	close_state:     Close_State,
	features:        [dynamic]Feature_Instance,
	on_did_change_phase: base.Emitter(Lifecycle_Phase),
	// The window got or lost the focus.
	on_did_change_focus: base.Emitter(bool),
	store:           base.Disposable_Store, // ends with the window, after the features and before the services
	closing:         bool, // no way back: the window is being torn down
}

// The services that editors need, all found through platform.services_get as well.
Editor_Services :: struct {
	languages:               ^ec.Language_Service,
	language_configurations: ^ec.Language_Configuration_Service,
	language_features:       ^ec.Language_Features_Service,
	models:                  ^ec.Model_Service,
	resource_configuration:  ^ec.Text_Resource_Configuration_Service,
	marker_decorations:      ^ec.Marker_Decorations_Service,
	semantic_styling:        ^ec.Semantic_Tokens_Styling_Service,
	debounce:                ^ec.Language_Feature_Debounce_Service,
	code_editors:            ^eb.Code_Editor_Service,
	worker:                  ^eb.Editor_Worker_Service,
}

Ui_Services :: struct {
	accessibility:     ^platform_ui.Workbench_Accessibility_Service,
	context_views:     ^platform_ui.Context_View_Service,
	context_menus:     ^platform_ui.Context_Menu_Service,
	action_widgets:    ^platform_ui.Action_Widget_Service,
	action_view_items: ^platform_ui.Action_View_Item_Service,
	lists:             ^platform_ui.List_Service,
	markdown:          ^platform_ui.Markdown_Renderer_Service,
	quick_input:       ^platform_ui.Quick_Input_Service,
}

// The window that a command runs in. Never nil inside a command handler.
workbench_of :: proc(services: ^platform.Services) -> ^Workbench {
	return platform.services_get(services, Workbench)
}

// ---------------------------------------------------------------------------------------------------------------------
// Features

// A feature gets one instance per window. This is how a feature package creates its services, status bar entries and listeners.
Feature :: struct {
	id:       string,
	data:     rawptr, // passed to `create`
	phase:    Lifecycle_Phase, // when `create` runs; .Starting = before the views and editors are restored
	create:   proc(data: rawptr, w: ^Workbench) -> rawptr, // the instance; see feature_instance
	destroy:  proc(instance: rawptr), // optional; in the reverse order of creation, while all services still exist
}

Feature_Instance :: struct {
	feature:  ^Feature,
	instance: rawptr,
}

Lifecycle_Phase :: enum u8 {
	Starting, // services exist, nothing is on the screen
	Ready, // the parts exist and the first frame can be drawn
	Restored, // the views and editors of the last session are open
	Eventually, // a few seconds later, when idle
}

// ---------------------------------------------------------------------------------------------------------------------
// View containers and views

View_Container_Location :: enum u8 {
	Side_Bar,
	Panel,
	Auxiliary_Bar, // the secondary side bar
}

// An icon of the activity bar or a tab of the panel. All strings of descriptors must live until shutdown.
View_Container_Descriptor :: struct {
	id:             string, // "workbench.view.explorer"
	title:          string,
	icon:           base.Theme_Icon,
	order:          f64,
	location:       View_Container_Location, // the user can move it
	hide_if_empty:  bool, // when none of its views is available
	hide_by_default: bool,
	is_default:     bool, // opens when its location shows for the first time
	merge_single_view: bool, // a single view has no header; its title joins that of the container
	open_command:   Maybe(View_Open_Command), // the command that shows it, with a menu item in View
}

View_Open_Command :: struct {
	id:             string, // "" = the id of the container
	title:          string, // "" = the title of the container
	mnemonic_title: string,
	keybinding:     platform.Keybindings,
}

View_Descriptor :: struct {
	id:              string, // "workbench.explorer.fileView"
	container_id:    string,
	name:            string,
	icon:            base.Theme_Icon, // for a view that was dragged out of its container
	order:           f64,
	weight:          f64, // share of the height when several views are open; 0 = 20
	when_:           ^platform.Context_Key_Expression, // available only while this is true
	collapsed:       bool, // at first
	hide_by_default: bool,
	cannot_hide:     bool,
	cannot_move:     bool,
	minimum_body_size: Maybe(f64), // 120
	maximum_body_size: Maybe(f64), // unlimited
	focus_command:   Maybe(View_Open_Command), // "<id>.focus" always exists
	data:            rawptr, // passed to `create`
	// Fills view.body. Runs when the view shows for the first time.
	create:          proc(data: rawptr, w: ^Workbench, view: ^View) -> View_Content,
}

// What a view does. All procedures are optional.
View_Content :: struct {
	data:        rawptr,
	layout:      proc(data: rawptr, width, height: f64), // of view.body
	focus:       proc(data: rawptr), // default: the body
	set_visible: proc(data: rawptr, visible: bool), // stop working while hidden
	save_state:  proc(data: rawptr), // now and then, and before the window closes
	destroy:     proc(data: rawptr),
}

// Shown in the body of a view while `when_` is true, usually because the view is empty.
View_Welcome_Content :: struct {
	view_id: string,
	content: string, // paragraphs separated by newlines; a line with only a link "[Open Folder](command:id)" is a button
	when_:   ^platform.Context_Key_Expression, // "default" content has nil
	order:   f64,
}

// ---------------------------------------------------------------------------------------------------------------------
// Commands

// A command with everything that leads to it. The strings and slices must live until shutdown, the slices are copied.
Command_Descriptor :: struct {
	id:             string,
	title:          string,
	mnemonic_title: string, // "&&Open File..."
	category:       string, // shown before the title in the palette
	icon:           base.Theme_Icon,
	precondition:   ^platform.Context_Key_Expression, // when it is enabled
	toggled:        ^platform.Context_Key_Expression, // when it has a check mark
	palette:        bool, // offer it in the command palette
	menus:          []platform.Action2_Menu,
	keybindings:    []platform.Keybinding_Rule, // id not needed
	metadata:       ^platform.Command_Metadata,
	requires_trust: bool, // asks for trust before it runs in an untrusted folder; not run without
	data:           rawptr,
	run:            proc(data: rawptr, w: ^Workbench, args: []any) -> ^base.Promise(base.Js_Value), // nil = done
}

// ---------------------------------------------------------------------------------------------------------------------
// Editors. The types are here because feature packages implement them; the groups are in the files of the editor area.

Editor_Input_Capability :: enum u8 {
	Readonly,
	Untitled,
	Singleton, // open in one group only
	Requires_Trust, // shows a placeholder in an untrusted folder
	Force_Reveal,
	Scratchpad, // no dirty dot; closing does not ask
	Can_Drop_Into_Editor,
	Can_Split_In_Group,
}
Editor_Input_Capabilities :: bit_set[Editor_Input_Capability;u16]

Editor_Title_Verbosity :: enum u8 {
	Short,
	Medium,
	Long,
}

Editor_Save_Reason :: enum u8 {
	Explicit,
	Auto,
	Focus_Change,
	Window_Change,
}

Editor_Save_Options :: struct {
	reason:           Editor_Save_Reason,
	force:            bool, // even when not dirty
	skip_participants: bool, // no formatting or trimming
	ignore_modified_since: bool, // overwrite newer changes on disk
	ignore_error_handler: bool,
}

Editor_Revert_Options :: struct {
	force: bool, // read again even when not dirty
	soft:  bool, // only forget the changes, do not read from disk
}

// What an editor shows; a tab. Reference counted: groups, history and closing dialogs share one. Create it with editor_input_init in
// your own struct (keep it the first field), release it with editor_input_release.
Editor_Input :: struct {
	type_id:                   string, // "workbench.editors.files.fileEditorInput"; finds the pane and the serializer
	editor_id:                 string, // "" or the id of the opener that made it
	resource:                  Maybe(base.Uri), // owned by the implementer
	preferred_resource:        Maybe(base.Uri),
	capabilities:              Editor_Input_Capabilities, // fire on_did_change_capabilities after changes
	using procs:               ^Editor_Input_Procs,
	on_did_change_label:       base.Emitter(struct{}),
	on_did_change_dirty:       base.Emitter(struct{}),
	on_did_change_capabilities: base.Emitter(struct{}),
	on_will_dispose:           base.Emitter(struct{}),
	refs:                      int,
	disposed:                  bool,
}

// `input` is the ^Editor_Input inside the implementer's struct. Only get_name and destroy are required.
Editor_Input_Procs :: struct {
	get_name:         proc(input: ^Editor_Input, allocator := context.allocator) -> string,
	get_description:  proc(input: ^Editor_Input, verbosity: Editor_Title_Verbosity, allocator := context.allocator) -> string,
	get_title:        proc(input: ^Editor_Input, verbosity: Editor_Title_Verbosity, allocator := context.allocator) -> string,
	get_icon:         proc(input: ^Editor_Input) -> base.Theme_Icon, // without: the icon of the resource
	get_label_classes: proc(input: ^Editor_Input, allocator := context.allocator) -> []string,
	matches:          proc(input, other: ^Editor_Input) -> bool, // without: same type and resource
	is_dirty:         proc(input: ^Editor_Input) -> bool,
	is_saving:        proc(input: ^Editor_Input) -> bool,
	// Asked before a dirty input closes: false = close without asking. Without: ask when dirty.
	needs_close_confirmation: proc(input: ^Editor_Input) -> bool,
	// The input's own question before it closes, for something else than unsaved changes. nil = nothing to ask; false = stay open.
	confirm_close:    proc(input: ^Editor_Input) -> ^base.Promise(bool),
	save:             proc(input: ^Editor_Input, options: Editor_Save_Options) -> ^base.Promise(^Editor_Input), // the input to show now; nil = failed or cancelled
	save_as:          proc(input: ^Editor_Input, options: Editor_Save_Options) -> ^base.Promise(^Editor_Input),
	revert:           proc(input: ^Editor_Input, options: Editor_Revert_Options) -> ^base.Promise(struct{}),
	copy:             proc(input: ^Editor_Input) -> ^Editor_Input, // for split; without: the same input is shared
	destroy:          proc(input: ^Editor_Input), // the last reference is gone; free the struct
}

// The widget that shows inputs of some types in one group. Reused for the next input that it can show.
Editor_Pane :: struct {
	descriptor:              ^Editor_Pane_Descriptor,
	data:                    rawptr,
	element:                 ^dom.Element, // owned by the implementer; the group inserts it
	minimum_width:           f64,
	minimum_height:          f64,
	using procs:             ^Editor_Pane_Procs,
	on_did_change_selection: base.Emitter(struct{}), // for the history of positions
	on_did_change_control:   base.Emitter(struct{}), // get_code_editor returns another editor
	on_did_focus:            base.Emitter(struct{}),
}

// Only set_input, layout and destroy are required.
Editor_Pane_Procs :: struct {
	// Settles when the input is on the screen. `options` may be nil and is borrowed for the call. The token is cancelled when the pane
	// gets another input.
	set_input:       proc(pane: ^Editor_Pane, input: ^Editor_Input, options: ^platform.Text_Editor_Options, token: base.Cancellation_Token) -> ^base.Promise(struct{}),
	set_options:     proc(pane: ^Editor_Pane, options: ^platform.Text_Editor_Options), // the same input again
	clear_input:     proc(pane: ^Editor_Pane),
	layout:          proc(pane: ^Editor_Pane, width, height: f64),
	focus:           proc(pane: ^Editor_Pane),
	has_focus:       proc(pane: ^Editor_Pane) -> bool, // without: the focus is inside of `element`
	set_visible:     proc(pane: ^Editor_Pane, visible: bool),
	get_code_editor: proc(pane: ^Editor_Pane) -> ^eb.Code_Editor, // the focused or main one; nil without text
	get_view_state:  proc(pane: ^Editor_Pane) -> base.Js_Value, // of the current input, from the heap allocator; given back in restore_view_state
	restore_view_state: proc(pane: ^Editor_Pane, state: base.Js_Value),
	get_selection:   proc(pane: ^Editor_Pane) -> Maybe(platform.Text_Editor_Selection),
	destroy:         proc(pane: ^Editor_Pane),
}

Editor_Pane_Descriptor :: struct {
	id:        string, // "workbench.editors.files.textFileEditor"
	name:      string, // "Text File Editor"
	input_types: []string, // the type_id values that it can show
	data:      rawptr,
	create:    proc(data: rawptr, w: ^Workbench) -> ^Editor_Pane,
}

Editor_Priority :: enum u8 {
	Builtin, // plain text
	Option, // only when the user chooses it with "Open With"
	Default, // wins over builtin
	Exclusive, // the only choice
}

// Makes inputs for resources. The best match wins: priority, then the longer pattern, then the later registration.
Editor_Opener :: struct {
	id:           string, // "default", "imagePreview.previewEditor"; for "Open With" and the setting workbench.editorAssociations
	label:        string,
	pattern:      string, // a glob for the file name or path ("*.png"), or "scheme:**"; "*" = everything
	priority:     Editor_Priority,
	data:         rawptr,
	// nil = cannot open this one, try the next. The reference goes to the caller.
	create_input: proc(data: rawptr, w: ^Workbench, untyped: platform.Untyped_Editor_Input) -> ^Editor_Input,
}

// Brings inputs back in the next session.
Editor_Serializer :: struct {
	type_id:     string,
	data:        rawptr,
	serialize:   proc(data: rawptr, w: ^Workbench, input: ^Editor_Input, allocator := context.allocator) -> (text: string, ok: bool),
	deserialize: proc(data: rawptr, w: ^Workbench, text: string) -> ^Editor_Input, // nil = gone; the reference goes to the caller
}

Open_Editor_Target :: enum u8 {
	Active_Group,
	Side_Group, // to the right, or below by the setting
}

Editor_Close_Result :: enum u8 {
	Closed,
	Cancelled,
}

// The editor groups as the shell and the features see them. The implementation fills every procedure. Inputs passed in keep their
// reference with the caller; returned pointers are borrowed.
Editor_Area :: struct {
	data:                           rawptr,
	element:                        ^dom.Element, // .part.editor; the layout inserts it
	on_did_active_editor_change:    base.Emitter(struct{}), // another input or pane is active
	on_did_visible_editors_change:  base.Emitter(struct{}),
	on_did_change_dirty:            base.Emitter(struct{}), // the number of dirty editors may have changed
	on_did_change_size_limits:      base.Emitter(struct{}),
	on_did_close_editor:            base.Emitter(^Editor_Input),

	minimum_size:                   proc(data: rawptr) -> (width, height: f64),
	layout:                         proc(data: rawptr, width, height: f64),
	focus:                          proc(data: rawptr), // the active editor, or the empty group
	// The editors of the last session. Settles when the visible ones are ready.
	restore:                        proc(data: rawptr) -> ^base.Promise(struct{}),
	save_state:                     proc(data: rawptr),

	active_input:                   proc(data: rawptr) -> ^Editor_Input, // nil = empty group
	active_pane:                    proc(data: rawptr) -> ^Editor_Pane,
	active_code_editor:             proc(data: rawptr) -> ^eb.Code_Editor,
	visible_inputs:                 proc(data: rawptr, allocator := context.allocator) -> []^Editor_Input,
	all_inputs:                     proc(data: rawptr, allocator := context.allocator) -> []^Editor_Input,
	group_count:                    proc(data: rawptr) -> int,

	// Resolves with the pane, or nil when the editor did not open. `untyped` is borrowed for the call.
	open:                           proc(data: rawptr, untyped: platform.Untyped_Editor_Input, target: Open_Editor_Target) -> ^base.Promise(^Editor_Pane),
	open_input:                     proc(data: rawptr, input: ^Editor_Input, options: platform.Text_Editor_Options, target: Open_Editor_Target) -> ^base.Promise(^Editor_Pane),
	close_input:                    proc(data: rawptr, input: ^Editor_Input) -> ^base.Promise(Editor_Close_Result), // in all groups; asks when dirty
	close_all:                      proc(data: rawptr) -> ^base.Promise(Editor_Close_Result),
	dirty_count:                    proc(data: rawptr) -> int,
	save_all:                       proc(data: rawptr, include_untitled: bool) -> ^base.Promise(bool), // false = one failed or was cancelled
	// Zen mode and the like: nil = as in the settings.
	set_show_tabs:                  proc(data: rawptr, mode: Maybe(string)), // "multiple", "single", "none"
	set_centered:                   proc(data: rawptr, centered: bool),
	is_centered:                    proc(data: rawptr) -> bool,
	destroy:                        proc(data: rawptr),
}

Editor_Area_Factory :: struct {
	data:   rawptr,
	create: proc(data: rawptr, w: ^Workbench) -> Editor_Area,
}

// ---------------------------------------------------------------------------------------------------------------------
// Closing

Close_Reason :: enum u8 {
	Close, // of the window
	Quit, // of the application
	Change_Folder, // the window goes on with another folder
}

// Asked before anything closes. Dirty files, running tasks and terminals use this.
Close_Participant :: struct {
	id:           string,
	data:         rawptr,
	// Resolves with true to keep the window open. nil = no objection.
	before_close: proc(data: rawptr, reason: Close_Reason) -> ^base.Promise(bool),
	// Nobody objected. The window waits for the promise (at most 10 seconds), for example for backups. Optional; nil = done.
	will_close:   proc(data: rawptr, reason: Close_Reason) -> ^base.Promise(struct{}),
}

// ---------------------------------------------------------------------------------------------------------------------
// Settings

// One setting: `schema.type`, `schema.description` and `schema.default` at least. Set `schema.restricted` for everything that decides
// which program runs: its value from an untrusted folder is ignored.
Setting :: struct {
	key:    string,
	schema: platform.Configuration_Property_Schema,
}

// ---------------------------------------------------------------------------------------------------------------------
// Popups

// A menu at the pointer or below an element. Actions come from the menu registry.
Popup_Menu :: struct {
	menu:         platform.Menu_Id,
	context_keys: ^platform.Context_Key_Service, // nil = the root
	args:         []any, // for the commands; must live until on_hide
	anchor:       base_ui.Context_Menu_Anchor,
	data:         rawptr,
	on_hide:      proc(data: rawptr), // optional
}

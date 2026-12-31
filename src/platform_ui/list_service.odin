// Ported from vscode/src/vs/platform/list/browser/listService.ts (MIT)
// Lists with the settings, the context keys and the way of opening elements that the workbench wants. Trees are in the package `trees`.
package platform_ui

import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// #region Context keys

LIST_SCROLL_AT_BOUNDARY_CONTEXT := platform.Raw_Context_Key{key = "listScrollAtBoundary", default_value = "none"} // "none", "top", "bottom", "both"
RAW_LIST_FOCUS_CONTEXT := platform.Raw_Context_Key{key = "listFocus", default_value = true}
TREE_STICKY_SCROLL_FOCUSED_CONTEXT := platform.Raw_Context_Key{key = "treestickyScrollFocused", default_value = false}
LIST_SUPPORTS_MULTI_SELECT_CONTEXT := platform.Raw_Context_Key{key = "listSupportsMultiselect", default_value = true}
LIST_HAS_SELECTION_OR_FOCUS_CONTEXT := platform.Raw_Context_Key{key = "listHasSelectionOrFocus", default_value = false}
LIST_DOUBLE_SELECTION_CONTEXT := platform.Raw_Context_Key{key = "listDoubleSelection", default_value = false}
LIST_MULTI_SELECTION_CONTEXT := platform.Raw_Context_Key{key = "listMultiSelection", default_value = false}
LIST_SELECTION_NAVIGATION_CONTEXT := platform.Raw_Context_Key{key = "listSelectionNavigation", default_value = false}
LIST_SUPPORTS_FIND_CONTEXT := platform.Raw_Context_Key{key = "listSupportsFind", default_value = true}
TREE_ELEMENT_CAN_COLLAPSE_CONTEXT := platform.Raw_Context_Key{key = "treeElementCanCollapse", default_value = false}
TREE_ELEMENT_HAS_PARENT_CONTEXT := platform.Raw_Context_Key{key = "treeElementHasParent", default_value = false}
TREE_ELEMENT_CAN_EXPAND_CONTEXT := platform.Raw_Context_Key{key = "treeElementCanExpand", default_value = false}
TREE_ELEMENT_HAS_CHILD_CONTEXT := platform.Raw_Context_Key{key = "treeElementHasChild", default_value = false}
TREE_FIND_OPEN_CONTEXT := platform.Raw_Context_Key{key = "treeFindOpen", default_value = false}

list_scroll_at_top_context :: proc() -> ^platform.Context_Key_Expression {
	return platform.context_key_expr_or(
		platform.raw_context_key_is_equal_to(LIST_SCROLL_AT_BOUNDARY_CONTEXT, "top"),
		platform.raw_context_key_is_equal_to(LIST_SCROLL_AT_BOUNDARY_CONTEXT, "both"),
	)
}

list_scroll_at_bottom_context :: proc() -> ^platform.Context_Key_Expression {
	return platform.context_key_expr_or(
		platform.raw_context_key_is_equal_to(LIST_SCROLL_AT_BOUNDARY_CONTEXT, "bottom"),
		platform.raw_context_key_is_equal_to(LIST_SCROLL_AT_BOUNDARY_CONTEXT, "both"),
	)
}

list_focus_context :: proc() -> ^platform.Context_Key_Expression {
	return platform.context_key_expr_and(
		platform.raw_context_key_expr(RAW_LIST_FOCUS_CONTEXT),
		platform.context_key_expr_not(platform.INPUT_FOCUSED_CONTEXT_KEY),
		platform.raw_context_key_to_negated(TREE_STICKY_SCROLL_FOCUSED_CONTEXT),
	)
}

// #endregion

// #region Service

// A widget of the service: a Workbench_List, or a tree of another package. Compared by `data`.
List_Widget :: struct {
	data:         rawptr,
	element:      ^dom.Element,
	on_did_focus: ^base.Emitter(struct{}),
	list:         ^Workbench_List, // nil for others
}

// Knows which list had the focus last. Found with platform.services_get(services, List_Service).
List_Service :: struct {
	services:            ^platform.Services,
	widgets:             [dynamic]^Registered_List,
	last_focused_widget: ^Registered_List,
}

@(private = "file")
Registered_List :: struct {
	using widget: List_Widget,
	service:      ^List_Service, // nil when the service is gone
	focus:        base.Disposable,
}

// Registers itself with the services. Free with list_service_destroy, after the lists.
list_service_create :: proc(services: ^platform.Services) -> ^List_Service {
	s := make_new(List_Service)
	s.services = services
	s.widgets.allocator = heap()
	platform.services_set(services, s)
	return s
}

list_service_destroy :: proc(s: ^List_Service) {
	if s == nil do return
	if platform.services_get(s.services, List_Service) == s do platform.services_set(s.services, (^List_Service)(nil))
	for w in s.widgets do w.service = nil
	delete(s.widgets)
	free(s, heap())
}

list_service_last_focused :: proc(s: ^List_Service) -> Maybe(List_Widget) {
	if s.last_focused_widget == nil do return nil
	return s.last_focused_widget.widget
}

@(private = "file")
set_last_focused :: proc(s: ^List_Service, w: ^Registered_List) {
	if s.last_focused_widget == w do return
	if s.last_focused_widget != nil do dom.remove_class(s.last_focused_widget.element, "last-focused")
	s.last_focused_widget = w
	if w != nil do dom.add_class(w.element, "last-focused")
}

// Dispose the result before the widget.
list_service_register :: proc(s: ^List_Service, widget: List_Widget) -> base.Disposable {
	for w in s.widgets do assert(w.data != widget.data, "Cannot register the same widget multiple times")
	w := make_new(Registered_List)
	w.widget, w.service = widget, s
	append(&s.widgets, w)
	if base_ui.is_active_element(widget.element) do set_last_focused(s, w)
	w.focus = base.subscribe(widget.on_did_focus, w, proc(data: rawptr, _: struct{}) {
		w := (^Registered_List)(data)
		if w.service != nil do set_last_focused(w.service, w)
	})
	return base.to_disposable(w, proc(data: rawptr) {
		w := (^Registered_List)(data)
		base.dispose(&w.focus)
		if s := w.service; s != nil {
			for other, i in s.widgets do if other == w {
				ordered_remove(&s.widgets, i)
				break
			}
			if s.last_focused_widget == w do set_last_focused(s, nil)
		}
		free_later(w)
	})
}

// #endregion

// #region Settings

LIST_MULTI_SELECT_MODIFIER_SETTING :: "workbench.list.multiSelectModifier"
LIST_OPEN_MODE_SETTING :: "workbench.list.openMode"
LIST_HORIZONTAL_SCROLLING_SETTING :: "workbench.list.horizontalScrolling"
LIST_DEFAULT_FIND_MODE_SETTING :: "workbench.list.defaultFindMode"
LIST_TYPE_NAVIGATION_MODE_SETTING :: "workbench.list.typeNavigationMode"
LIST_KEYBOARD_NAVIGATION_SETTING :: "workbench.list.keyboardNavigation"
LIST_SCROLL_BY_PAGE_SETTING :: "workbench.list.scrollByPage"
LIST_DEFAULT_FIND_MATCH_TYPE_SETTING :: "workbench.list.defaultFindMatchType"
LIST_SMOOTH_SCROLLING_SETTING :: "workbench.list.smoothScrolling"
LIST_MOUSE_WHEEL_SCROLL_SENSITIVITY_SETTING :: "workbench.list.mouseWheelScrollSensitivity"
LIST_FAST_SCROLL_SENSITIVITY_SETTING :: "workbench.list.fastScrollSensitivity"
TREE_INDENT_SETTING :: "workbench.tree.indent"
TREE_RENDER_INDENT_GUIDES_SETTING :: "workbench.tree.renderIndentGuides"
TREE_EXPAND_MODE_SETTING :: "workbench.tree.expandMode"
TREE_COLLAPSE_RECURSIVE_SETTING :: "workbench.tree.collapseRecursive"
TREE_AUTO_COLLAPSE_CHECKED_FOLDERS_SETTING :: "workbench.tree.autoCollapseCheckedFolders"
TREE_STICKY_SCROLL_SETTING :: "workbench.tree.enableStickyScroll"
TREE_STICKY_SCROLL_MAX_ITEM_COUNT_SETTING :: "workbench.tree.stickyScrollMaxItemCount"

@(private = "file", rodata)
multi_select_modifier_docs := []string {
	"Maps to `Control` on Windows and Linux and to `Command` on macOS.",
	"Maps to `Alt` on Windows and Linux and to `Option` on macOS.",
}
@(private = "file", rodata)
find_mode_docs := []string {
	"Highlight elements when searching. Further up and down navigation will traverse only the highlighted elements.",
	"Filter elements when searching.",
}
@(private = "file", rodata)
keyboard_navigation_docs := []string {
	"Simple keyboard navigation focuses elements which match the keyboard input. Matching is done only on prefixes.",
	"Highlight keyboard navigation highlights elements which match the keyboard input. Further up and down navigation will traverse only the highlighted elements.",
	"Filter keyboard navigation will filter out and hide all the elements which do not match the keyboard input.",
}
@(private = "file", rodata)
find_match_type_docs := []string{"Use fuzzy matching when searching.", "Use contiguous matching when searching."}

@(private = "file")
multi_select_modifiers := [?]base.Js_Value{"ctrlCmd", "alt"}
@(private = "file")
click_modes := [?]base.Js_Value{"singleClick", "doubleClick"}
@(private = "file")
indent_guides := [?]base.Js_Value{"none", "onHover", "always"}
@(private = "file")
find_modes := [?]base.Js_Value{"highlight", "filter"}
@(private = "file")
keyboard_navigations := [?]base.Js_Value{"simple", "highlight", "filter"}
@(private = "file")
find_match_types := [?]base.Js_Value{"fuzzy", "contiguous"}
@(private = "file")
type_navigation_modes := [?]base.Js_Value{"automatic", "trigger"}

// Upstream registers these when the module loads. Call once at startup.
register_list_configuration :: proc() {
	n := platform.configuration_node_create("workbench", "Workbench", 7)
	add :: proc(n: ^platform.Configuration_Node, key: string, schema: platform.Configuration_Property_Schema) {
		platform.configuration_node_add_property(n, key, schema)
	}
	add(n, LIST_MULTI_SELECT_MODIFIER_SETTING, {
		type = {.String}, enum_ = multi_select_modifiers[:], markdown_enum_descriptions = multi_select_modifier_docs, default = "ctrlCmd",
		description = "The modifier to be used to add an item in trees and lists to a multi-selection with the mouse (for example in the explorer, open editors and scm view). The 'Open to Side' mouse gestures - if supported - will adapt such that they do not conflict with the multiselect modifier.",
	})
	add(n, LIST_OPEN_MODE_SETTING, {
		type = {.String}, enum_ = click_modes[:], default = "singleClick",
		description = "Controls how to open items in trees and lists using the mouse (if supported). Note that some trees and lists might choose to ignore this setting if it is not applicable.",
	})
	add(n, LIST_HORIZONTAL_SCROLLING_SETTING, {
		type = {.Boolean}, default = false,
		description = "Controls whether lists and trees support horizontal scrolling in the workbench. Warning: turning on this setting has a performance implication.",
	})
	add(n, LIST_SCROLL_BY_PAGE_SETTING, {type = {.Boolean}, default = false, description = "Controls whether clicks in the scrollbar scroll page by page."})
	add(n, TREE_INDENT_SETTING, {type = {.Number}, default = f64(8), minimum = 4, maximum = 40, description = "Controls tree indentation in pixels."})
	add(n, TREE_RENDER_INDENT_GUIDES_SETTING, {
		type = {.String}, enum_ = indent_guides[:], default = "onHover", description = "Controls whether the tree should render indent guides.",
	})
	add(n, LIST_SMOOTH_SCROLLING_SETTING, {type = {.Boolean}, default = false, description = "Controls whether lists and trees have smooth scrolling."})
	add(n, LIST_MOUSE_WHEEL_SCROLL_SENSITIVITY_SETTING, {
		type = {.Number}, default = f64(1), markdown_description = "A multiplier to be used on the `deltaX` and `deltaY` of mouse wheel scroll events.",
	})
	add(n, LIST_FAST_SCROLL_SENSITIVITY_SETTING, {
		type = {.Number}, default = f64(5), markdown_description = "Scrolling speed multiplier when pressing `Alt`.",
	})
	add(n, LIST_DEFAULT_FIND_MODE_SETTING, {
		type = {.String}, enum_ = find_modes[:], enum_descriptions = find_mode_docs, default = "highlight",
		description = "Controls the default find mode for lists and trees in the workbench.",
	})
	add(n, LIST_KEYBOARD_NAVIGATION_SETTING, {
		type = {.String}, enum_ = keyboard_navigations[:], enum_descriptions = keyboard_navigation_docs, default = "highlight",
		description = "Controls the keyboard navigation style for lists and trees in the workbench. Can be simple, highlight and filter.",
		deprecated = true,
		deprecation_message = "Please use 'workbench.list.defaultFindMode' and 'workbench.list.typeNavigationMode' instead.",
	})
	add(n, LIST_DEFAULT_FIND_MATCH_TYPE_SETTING, {
		type = {.String}, enum_ = find_match_types[:], enum_descriptions = find_match_type_docs, default = "fuzzy",
		description = "Controls the type of matching used when searching lists and trees in the workbench.",
	})
	add(n, TREE_EXPAND_MODE_SETTING, {
		type = {.String}, enum_ = click_modes[:], default = "singleClick",
		description = "Controls how tree folders are expanded when clicking the folder names. Note that some trees and lists might choose to ignore this setting if it is not applicable.",
	})
	add(n, TREE_COLLAPSE_RECURSIVE_SETTING, {
		type = {.Boolean}, default = false,
		markdown_description = "Controls whether collapsing a folder in a tree also collapses all its subfolders. Hold `Alt` (`Option` on macOS) while clicking to reverse this behavior.",
	})
	add(n, TREE_AUTO_COLLAPSE_CHECKED_FOLDERS_SETTING, {
		type = {.Boolean}, default = false,
		description = "Controls whether folders in trees are automatically collapsed when all their sub-items have been checked. This setting applies to tree views that support checkboxes.",
	})
	add(n, TREE_STICKY_SCROLL_SETTING, {type = {.Boolean}, default = true, description = "Controls whether sticky scrolling is enabled in trees."})
	add(n, TREE_STICKY_SCROLL_MAX_ITEM_COUNT_SETTING, {
		type = {.Number}, minimum = 1, default = f64(7),
		markdown_description = "Controls the number of sticky elements displayed in the tree when `#workbench.tree.enableStickyScroll#` is enabled.",
	})
	add(n, LIST_TYPE_NAVIGATION_MODE_SETTING, {
		type = {.String}, enum_ = type_navigation_modes[:], default = "automatic",
		markdown_description = "Controls how type navigation works in lists and trees in the workbench. When set to `trigger`, type navigation begins once the `list.triggerTypeNavigation` command is run.",
	})
	platform.configuration_registry_register_configuration(platform.get_configuration_registry(), n)
}

// #endregion

// #region Opening elements

// `element` is borrowed. `browser_event` lives during the callback and may be nil.
List_Open_Event :: struct {
	editor_options: platform.Editor_Options, // preserve_focus, pinned and reveal_if_visible are set
	side_by_side:   bool,
	element:        rawptr,
	browser_event:  ^dom.Event,
}

// The event that a command gives to list_set_selection so that the selected element opens. Nothing on the screen dispatched it.
Selection_Keyboard_Event :: struct {
	using event:    dom.Event, // first field
	preserve_focus: Maybe(bool),
	pinned:         Maybe(bool),
}

@(private = "file")
selection_event_marker: u8

// In the temp allocator.
get_selection_keyboard_event :: proc(preserve_focus: Maybe(bool) = nil, pinned: Maybe(bool) = nil) -> ^dom.Event {
	e := new(Selection_Keyboard_Event, context.temp_allocator)
	e.type = .Key_Down
	e.user = &selection_event_marker
	e.preserve_focus, e.pinned = preserve_focus, pinned
	return &e.event
}

// #endregion

// #region List

Workbench_List_Options :: struct {
	using list:           base_ui.List_Options,
	override_styles:      Maybe(base_ui.List_Styles), // default: DEFAULT_LIST_STYLES
	selection_navigation: bool, // the arrow keys move the selection too
	open_on_single_click: Maybe(bool), // default: the setting workbench.list.openMode
	context_keys:         ^platform.Context_Key_Service, // the parent of the list's own; default: the root
}

// A list or a paged list. The fields are read-only for users.
Workbench_List :: struct {
	list:                 ^base_ui.List, // for the focus, the selection and the layout; of a paged list, the inner list
	paged:                ^base_ui.Paged_List, // or nil
	services:             ^platform.Services,
	context_keys:         ^platform.Context_Key_Service, // scoped to the list
	on_did_open:          base.Emitter(List_Open_Event),
	open_on_single_click: bool,
	alt_selects_multiple: bool, // useAltAsMultipleSelectionModifier
	horizontal_scrolling: Maybe(bool), // of the options
	open_mode_is_setting: bool,
	in_multi_chord:       bool,
	scroll_boundary:      platform.Context_Key,
	supports_multi:       platform.Context_Key,
	has_selection:        platform.Context_Key,
	double_selection:     platform.Context_Key,
	multi_selection:      platform.Context_Key,
	store:                base.Disposable_Store,
}

// `user` names the list in error messages. The commands of the workbench move the focus, so keyboard_support is off by default.
// Free with workbench_list_destroy.
workbench_list_create :: proc(
	services: ^platform.Services,
	user: string,
	container: ^dom.Element,
	virtual_delegate: base_ui.List_Virtual_Delegate,
	renderers: []base_ui.List_Renderer,
	options := Workbench_List_Options{},
) -> ^Workbench_List {
	w := make_new(Workbench_List)
	list_options := prepare_options(w, services, options)
	w.list = base_ui.list_create(user, container, virtual_delegate, renderers, list_options)
	finish(w, options)

	base.store_add(&w.store, base.subscribe(&w.list.on_did_change_selection, w, on_selection))
	base.store_add(&w.store, base.subscribe(&w.list.on_pointer, w, on_pointer))
	base.store_add(&w.store, base.subscribe(&w.list.view.on_mouse_dbl_click, w, on_double_click))
	base.store_add(&w.store, base.subscribe(&w.list.on_did_change_focus, w, proc(data: rawptr, _: base_ui.List_Event) {
		w := (^Workbench_List)(data)
		platform.context_key_set(w.has_selection, len(base_ui.list_get_selection(w.list)) > 0 || len(base_ui.list_get_focus(w.list)) > 0)
	}))
	return w
}

// See base_ui.Paged_List. Its elements are open in on_did_open only when they are loaded.
workbench_paged_list_create :: proc(
	services: ^platform.Services,
	user: string,
	container: ^dom.Element,
	virtual_delegate: base_ui.List_Virtual_Delegate,
	renderers: []base_ui.Paged_Renderer,
	options := Workbench_List_Options{},
) -> ^Workbench_List {
	w := make_new(Workbench_List)
	list_options := prepare_options(w, services, options)
	w.paged = base_ui.paged_list_create(user, container, virtual_delegate, renderers, list_options)
	w.list = w.paged.list
	finish(w, options)

	base.store_add(&w.store, base.subscribe(&w.paged.on_did_change_selection, w, on_selection))
	base.store_add(&w.store, base.subscribe(&w.paged.on_pointer, w, on_pointer))
	base.store_add(&w.store, base.subscribe(&w.paged.on_mouse_dbl_click, w, on_double_click))
	return w
}

// Not inside a callback of the list.
workbench_list_destroy :: proc(w: ^Workbench_List) {
	if w == nil do return
	base.store_destroy(&w.store)
	platform.context_key_service_destroy(w.context_keys)
	if w.paged != nil do base_ui.paged_list_destroy(w.paged)
	else do base_ui.list_destroy(w.list)
	base.emitter_destroy(&w.on_did_open)
	free_later(w)
}

workbench_list_update_options :: proc(w: ^Workbench_List, options: base_ui.List_Options_Update, override_styles: Maybe(base_ui.List_Styles) = nil) {
	base_ui.list_update_options(w.list, options)
	if styles, ok := override_styles.?; ok do base_ui.list_style(w.list, styles)
	if multi, ok := options.multiple_selection_support.?; ok do platform.context_key_set(w.supports_multi, multi)
}

@(private = "file")
prepare_options :: proc(w: ^Workbench_List, services: ^platform.Services, options: Workbench_List_Options) -> base_ui.List_Options {
	c := services.configuration
	w.services = services
	w.store.items.allocator = heap()
	w.alt_selects_multiple = alt_selects_multiple(c)
	w.horizontal_scrolling = options.horizontal_scrolling
	w.open_mode_is_setting = options.open_on_single_click == nil
	w.open_on_single_click = options.open_on_single_click.? or_else opens_on_single_click(c)

	o := options.list
	if o.keyboard_support == nil do o.keyboard_support = false
	if o.horizontal_scrolling == nil do o.horizontal_scrolling = platform.configuration_service_get_bool(c, LIST_HORIZONTAL_SCROLLING_SETTING)
	o.smooth_scrolling = platform.configuration_service_get_bool(c, LIST_SMOOTH_SCROLLING_SETTING)
	o.mouse_wheel_scroll_sensitivity = platform.configuration_service_get_number(c, LIST_MOUSE_WHEEL_SCROLL_SENSITIVITY_SETTING, 1)
	o.fast_scroll_sensitivity = platform.configuration_service_get_number(c, LIST_FAST_SCROLL_SENSITIVITY_SETTING, 5)
	o.scroll_by_page = platform.configuration_service_get_bool(c, LIST_SCROLL_BY_PAGE_SETTING)
	if o.multiple_selection_controller == nil {
		o.multiple_selection_controller = base_ui.List_Multiple_Selection_Controller {
			data = w,
			is_selection_single_change_event = proc(data: rawptr, e: base_ui.List_Mouse_Event) -> bool {
				if (^Workbench_List)(data).alt_selects_multiple do return e.browser_event.alt_key
				return base_ui.is_selection_single_change_event(e)
			},
			is_selection_range_change_event = proc(_: rawptr, e: base_ui.List_Mouse_Event) -> bool {return base_ui.is_selection_range_change_event(e)},
		}
	}
	o.keyboard_navigation_delegate = {
		data = w,
		might_produce_printable_character = proc(data: rawptr, e: ^base_ui.Standard_Keyboard_Event) -> bool {
			return platform.keybinding_service_might_produce_printable_character((^Workbench_List)(data).services.keybindings, to_keyboard_event(e))
		},
		event_filter = type_navigation_filter,
	}
	return o
}

// Keys that start or continue a keybinding do not navigate.
@(private = "file")
type_navigation_filter :: proc(data: rawptr, e: ^base_ui.Standard_Keyboard_Event) -> bool {
	w := (^Workbench_List)(data)
	if base.is_modifier_key(e.key_code) do return false
	if w.in_multi_chord {
		w.in_multi_chord = false
		return false
	}
	result := platform.keybinding_service_soft_dispatch(w.services.keybindings, to_keyboard_event(e), e.target)
	w.in_multi_chord = result.kind == .More_Chords_Needed
	return result.kind == .No_Matching_Kb
}

@(private = "file")
finish :: proc(w: ^Workbench_List, options: Workbench_List_Options) {
	services := w.services
	element := base_ui.list_get_html_element(w.list)
	parent := options.context_keys if options.context_keys != nil else services.context_keys
	w.context_keys = platform.context_key_service_create_scoped(parent, element)
	platform.raw_context_key_bind_to(RAW_LIST_FOCUS_CONTEXT, w.context_keys)
	w.scroll_boundary = platform.raw_context_key_bind_to(LIST_SCROLL_AT_BOUNDARY_CONTEXT, w.context_keys)
	w.supports_multi = platform.raw_context_key_bind_to(LIST_SUPPORTS_MULTI_SELECT_CONTEXT, w.context_keys)
	platform.context_key_set(w.supports_multi, options.multiple_selection_support.? or_else true)
	platform.context_key_set(platform.raw_context_key_bind_to(LIST_SELECTION_NAVIGATION_CONTEXT, w.context_keys), options.selection_navigation)
	if w.paged == nil {
		w.has_selection = platform.raw_context_key_bind_to(LIST_HAS_SELECTION_OR_FOCUS_CONTEXT, w.context_keys)
		w.double_selection = platform.raw_context_key_bind_to(LIST_DOUBLE_SELECTION_CONTEXT, w.context_keys)
		w.multi_selection = platform.raw_context_key_bind_to(LIST_MULTI_SELECTION_CONTEXT, w.context_keys)
	}

	update_scroll_boundary(w)
	base.store_add(&w.store, base.subscribe(base_ui.list_view_on_did_scroll(w.list.view), w, proc(data: rawptr, _: base.Scroll_Event) {
		update_scroll_boundary((^Workbench_List)(data))
	}))
	if lists := platform.services_get(services, List_Service); lists != nil {
		base.store_add(&w.store, list_service_register(lists, {w, element, &w.list.on_did_focus, w}))
	}
	base_ui.list_style(w.list, options.override_styles.? or_else DEFAULT_LIST_STYLES)
	base.store_add(&w.store, base.subscribe(&services.configuration.on_did_change_configuration, w, on_configuration))
}

@(private = "file")
update_scroll_boundary :: proc(w: ^Workbench_List) {
	top := base_ui.list_get_scroll_top(w.list)
	at_top := top == 0
	at_bottom := base_ui.list_scroll_height(w.list) - base_ui.list_render_height(w.list) - top < 1 // the height is rounded
	value := "none"
	if at_top && at_bottom do value = "both"
	else if at_top do value = "top"
	else if at_bottom do value = "bottom"
	platform.context_key_set(w.scroll_boundary, value)
}

@(private = "file")
alt_selects_multiple :: proc(c: ^platform.Configuration_Service) -> bool {
	return platform.configuration_service_get_string(c, LIST_MULTI_SELECT_MODIFIER_SETTING) == "alt"
}

@(private = "file")
opens_on_single_click :: proc(c: ^platform.Configuration_Service) -> bool {
	return platform.configuration_service_get_string(c, LIST_OPEN_MODE_SETTING) != "doubleClick"
}

@(private = "file")
on_configuration :: proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
	w := (^Workbench_List)(data)
	c := w.services.configuration
	changed :: proc(e: ^platform.Configuration_Change_Event, key: string) -> bool {
		return platform.configuration_change_event_affects_configuration(e, key)
	}
	if changed(e, LIST_MULTI_SELECT_MODIFIER_SETTING) do w.alt_selects_multiple = alt_selects_multiple(c)
	if w.open_mode_is_setting && changed(e, LIST_OPEN_MODE_SETTING) do w.open_on_single_click = opens_on_single_click(c)

	update: base_ui.List_Options_Update
	if changed(e, LIST_HORIZONTAL_SCROLLING_SETTING) && w.horizontal_scrolling == nil {
		update.horizontal_scrolling = platform.configuration_service_get_bool(c, LIST_HORIZONTAL_SCROLLING_SETTING)
	}
	if changed(e, LIST_SCROLL_BY_PAGE_SETTING) do update.scroll_by_page = platform.configuration_service_get_bool(c, LIST_SCROLL_BY_PAGE_SETTING)
	if changed(e, LIST_SMOOTH_SCROLLING_SETTING) do update.smooth_scrolling = platform.configuration_service_get_bool(c, LIST_SMOOTH_SCROLLING_SETTING)
	if changed(e, LIST_MOUSE_WHEEL_SCROLL_SENSITIVITY_SETTING) {
		update.mouse_wheel_scroll_sensitivity = platform.configuration_service_get_number(c, LIST_MOUSE_WHEEL_SCROLL_SENSITIVITY_SETTING, 1)
	}
	if changed(e, LIST_FAST_SCROLL_SENSITIVITY_SETTING) {
		update.fast_scroll_sensitivity = platform.configuration_service_get_number(c, LIST_FAST_SCROLL_SENSITIVITY_SETTING, 5)
	}
	if update != {} do base_ui.list_update_options(w.list, update)
}

@(private = "file")
on_selection :: proc(data: rawptr, e: base_ui.List_Event) {
	w := (^Workbench_List)(data)
	if w.paged == nil {
		count := len(base_ui.list_get_selection(w.list))
		platform.context_key_service_begin_buffer_change_events(w.context_keys)
		platform.context_key_set(w.has_selection, count > 0 || len(base_ui.list_get_focus(w.list)) > 0)
		platform.context_key_set(w.multi_selection, count > 1)
		platform.context_key_set(w.double_selection, count == 2)
		platform.context_key_service_end_buffer_change_events(w.context_keys)
	}

	b := e.browser_event
	if b == nil || len(e.elements) != 1 do return
	if b.type != .Key_Down && b.type != .Key_Up do return
	preserve_focus, pinned := true, false
	if b.user == &selection_event_marker {
		s := (^Selection_Keyboard_Event)(b)
		preserve_focus = s.preserve_focus.? or_else true
		pinned = s.pinned.? or_else !preserve_focus
	}
	open(w, e.elements[0], preserve_focus, pinned, false, b)
}

@(private = "file")
on_pointer :: proc(data: rawptr, e: base_ui.List_Mouse_Event) {
	w := (^Workbench_List)(data)
	b := e.browser_event
	if !w.open_on_single_click || b.detail == 2 do return
	open(w, e.element, true, b.button == 1, b.ctrl_key || b.meta_key || b.alt_key, b)
}

@(private = "file")
on_double_click :: proc(data: rawptr, e: base_ui.List_Mouse_Event) {
	b := e.browser_event
	if b == nil do return
	open((^Workbench_List)(data), e.element, false, true, b.ctrl_key || b.meta_key || b.alt_key, b)
}

@(private = "file")
open :: proc(w: ^Workbench_List, element: rawptr, preserve_focus, pinned, side_by_side: bool, e: ^dom.Event) {
	if element == nil do return
	base.fire(&w.on_did_open, List_Open_Event {
		editor_options = {preserve_focus = preserve_focus, pinned = pinned, reveal_if_visible = true},
		side_by_side = side_by_side,
		element = element,
		browser_event = e,
	})
}

// #endregion

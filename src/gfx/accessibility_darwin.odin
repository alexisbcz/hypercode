// NSAccessibility for the content of a window: one object for each node that a client asked about, made on demand. It only holds the id of the
// node, so a client may keep it for longer than the node lives; then it answers with nothing. See accessibility.odin.
//
// Roles, subroles and notifications follow what browsers give VoiceOver for the same ARIA roles.
package gfx

import "base:runtime"
import NS "core:sys/darwin/Foundation"

foreign import AppKit "system:AppKit.framework"

@(private = "file", default_calling_convention = "c")
foreign AppKit {
	NSAccessibilityPostNotification :: proc(element, notification: id) ---
	NSAccessibilityPostNotificationWithUserInfo :: proc(element, notification, info: id) ---
	NSAccessibilityUnignoredAncestor :: proc(element: id) -> id ---
	NSAccessibilityActionDescription :: proc(action: id) -> id ---
	NSAccessibilityRoleDescription :: proc(role, subrole: id) -> id ---
	NSAccessibilityAnnouncementKey, NSAccessibilityPriorityKey: id
	NSAccessibilityAnnouncementRequestedNotification: id
}

@(private = "file")
Entry :: struct { object: id, window: ^Window_Impl } // object: retained

@(private = "file")
elements: map[Accessible_Id]Entry

@(private = "file")
Screen_Reader_Listener :: struct { data: rawptr, call: proc(data: rawptr, running: bool) }

@(private = "file")
listeners: [dynamic]Screen_Reader_Listener

// ---- objects ----

@(private = "file")
element_class: id

@(private = "file")
element_of :: proc(w: ^Window_Impl, node: Accessible_Id) -> id {
	if node == 0 do return nil
	if e, ok := elements[node]; ok do return e.object
	if elements.allocator.procedure == nil do elements.allocator = app.ctx.allocator
	if element_class == nil do register_element_class()
	object := send(id, send(id, element_class, "alloc"), "init")
	object_slot(object)^ = rawptr(uintptr(node))
	elements[node] = {object, w}
	return object
}

@(private = "file")
array_of :: proc(w: ^Window_Impl, nodes: []Accessible_Id) -> id {
	array := send(id, class("NSMutableArray"), "arrayWithCapacity:", uint(len(nodes)))
	for n in nodes do send(nil, array, "addObject:", element_of(w, n))
	return array
}

// What a callback works on. Pair with leave.
@(private = "file")
Call :: struct {
	w:    ^Window_Impl, // nil: the node or its window is gone
	node: Accessible_Id,
	src:  ^Accessible_Source,
	a:    Accessible,
}

@(private = "file")
enter :: proc(self: id) -> (c: Call) {
	node := Accessible_Id(uintptr(object_slot(self)^))
	entry, known := elements[node]
	if !known || entry.window.destroyed || entry.window.accessible.data == nil do return
	info, ok := entry.window.accessible.describe(entry.window.accessible.data, node)
	if !ok do return
	window_enter(entry.window)
	return {entry.window, node, &entry.window.accessible, info}
}
@(private = "file")
leave :: proc(c: Call) { if c.w != nil do window_leave(c.w) }

// ---- the window's side ----

// Where the answers about the content of the window come from. A zero source takes all elements away. window_destroy does that too.
window_set_accessible_source :: proc(w: ^Window, source: Accessible_Source) {
	i := impl(w)
	i.accessible = source
	if source.data == nil do drop_elements(i)
}

@(private = "file")
drop_elements :: proc(w: ^Window_Impl) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	gone := make([dynamic]Accessible_Id, 0, len(elements), context.temp_allocator)
	for node, e in elements do if e.window == w do append(&gone, node)
	for node in gone do window_accessible_gone(&w.base, node)
}

window_accessible_gone :: proc(w: ^Window, node: Accessible_Id) {
	e, known := elements[node]
	if !known do return
	autorelease_pool()
	delete_key(&elements, node)
	NSAccessibilityPostNotification(e.object, ns_string("AXUIElementDestroyed"))
	release(e.object)
}

window_accessible_event :: proc(w: ^Window, node: Accessible_Id, event: Accessible_Event) {
	i := impl(w)
	if i.destroyed || i.accessible.data == nil do return
	autorelease_pool()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	object := element_of(i, node)
	if object == nil {
		if event == .Focus do NSAccessibilityPostNotification(i.window, ns_string("AXFocusedUIElementChanged"))
		return
	}
	a, _ := i.accessible.describe(i.accessible.data, node)
	is_table := a.role == .Tree || a.role == .Treegrid || a.role == .Table || a.role == .Grid
	name: string
	switch event {
	case .Focus: name = "AXFocusedUIElementChanged"
	case .Name: name = "AXTitleChanged"
	case .Value, .State: name = "AXValueChanged"
	case .Selection: name = "AXSelectedTextChanged"
	case .Selected_Items: name = "AXSelectedRowsChanged" if is_table else "AXSelectedChildrenChanged"
	case .Expanded: name = "AXRowExpanded" if a.role == .Treeitem || a.role == .Row else "AXExpandedChanged"
	case .Collapsed: name = "AXRowCollapsed" if a.role == .Treeitem || a.role == .Row else "AXExpandedChanged"
	case .Layout: name = "AXRowCountChanged" if is_table else "AXLayoutChanged"
	}
	NSAccessibilityPostNotification(object, ns_string(name))
}

// The screen reader says `text`: at once, or when it has finished.
window_announce :: proc(w: ^Window, text: string, assertive: bool) {
	i := impl(w)
	if i.destroyed do return
	autorelease_pool()
	MEDIUM, HIGH :: int(50), int(90)
	info := ns_dictionary()
	ns_set(info, NSAccessibilityAnnouncementKey, ns_string(text))
	ns_set(info, NSAccessibilityPriorityKey, ns_int(HIGH if assertive else MEDIUM))
	NSAccessibilityPostNotificationWithUserInfo(i.window, NSAccessibilityAnnouncementRequestedNotification, info)
}

// ---- VoiceOver ----

screen_reader_is_running :: proc() -> bool {
	return send(bool, send(id, class("NSWorkspace"), "sharedWorkspace"), "isVoiceOverEnabled")
}

// Calls back on the main thread when VoiceOver starts or ends. `data` names the subscription.
screen_reader_subscribe :: proc(data: rawptr, call: proc(data: rawptr, running: bool)) {
	if listeners.allocator.procedure == nil {
		listeners.allocator = app.ctx.allocator
		make_class("HypercodeVoiceOverObserver", "NSObject", {}, {
			{"observeValueForKeyPath:ofObject:change:context:", rawptr(voice_over_changed), "v@:@@@^v"},
		})
		// One observer for the life of the process
		send(
			nil, send(id, class("NSWorkspace"), "sharedWorkspace"), "addObserver:forKeyPath:options:context:",
			new_object("HypercodeVoiceOverObserver"), ns_string("voiceOverEnabled"), uint(0), rawptr(nil),
		)
	}
	append(&listeners, Screen_Reader_Listener{data, call})
}

screen_reader_unsubscribe :: proc(data: rawptr) {
	for l, i in listeners do if l.data == data {
		ordered_remove(&listeners, i)
		return
	}
}

@(private = "file")
voice_over_changed :: proc "c" (self: id, _: SEL, path, object, change: id, ctx: rawptr) {
	context = app.ctx
	app_post(nil, proc(_: rawptr) { // the notice can come on another thread
		running := screen_reader_is_running()
		for i := 0; i < len(listeners); i += 1 do listeners[i].call(listeners[i].data, running)
	})
}

// ---- the view ----

@(private = "file")
view_of :: proc(self: id) -> ^Window_Impl {
	w := (^Window_Impl)(object_slot(self)^)
	return w if w != nil && !w.destroyed && w.accessible.data != nil else nil
}

@(private = "file")
view_is_element :: proc "c" (self: id, _: SEL) -> NS.BOOL { return false } // its children belong to the window

@(private = "file")
view_children :: proc "c" (self: id, _: SEL) -> id {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	w := view_of(self)
	if w == nil do return ns_array()
	return array_of(w, w.accessible.root(w.accessible.data))
}

@(private = "file")
from_screen :: proc(w: ^Window_Impl, point: NSPoint) -> Vec2 {
	return event_position(w, send(NSPoint, w.window, "convertPointFromScreen:", point))
}

@(private = "file")
to_screen :: proc(w: ^Window_Impl, r: Rect) -> NSRect {
	in_window := send(NSRect, w.view, "convertRect:toView:", NSRect{f64(r.x), f64(r.y), f64(r.w), f64(r.h)}, id(nil))
	return send(NSRect, w.window, "convertRectToScreen:", in_window)
}

@(private = "file")
view_hit_test :: proc "c" (self: id, _: SEL, point: NSPoint) -> id {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	w := view_of(self)
	if w == nil do return nil
	if e := element_of(w, w.accessible.hit(w.accessible.data, from_screen(w, point))); e != nil do return e
	return NSAccessibilityUnignoredAncestor(self)
}

@(private = "file")
view_focused :: proc "c" (self: id, _: SEL) -> id {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	w := view_of(self)
	if w == nil do return nil
	if e := element_of(w, w.accessible.focus(w.accessible.data)); e != nil do return e
	return NSAccessibilityUnignoredAncestor(self)
}

// For the class of the view.
@(private)
accessibility_methods :: proc() -> []Method {
	out := make([dynamic]Method, 0, 5, context.temp_allocator)
	append(&out, ..[]Method{
		{"isAccessibilityElement", rawptr(view_is_element), "B@:"},
		{"accessibilityChildren", rawptr(view_children), "@@:"},
		{"accessibilityChildrenInNavigationOrder", rawptr(view_children), "@@:"},
		{"accessibilityHitTest:", rawptr(view_hit_test), "@@:{CGPoint=dd}"},
		{"accessibilityFocusedUIElement", rawptr(view_focused), "@@:"},
	})
	return out[:]
}

// ---- roles ----

@(private = "file")
role_names :: proc(a: ^Accessible) -> (role, subrole: string) {
	popup := .Has_Popup in a.states
	switch a.role {
	case .None, .Generic, .Presentation, .Group, .Paragraph, .Listitem, .Rowgroup, .Radiogroup: return "AXRadioGroup" if a.role == .Radiogroup else "AXGroup", ""
	case .Alert: return "AXGroup", "AXApplicationAlert"
	case .Alertdialog: return "AXGroup", "AXApplicationAlertDialog"
	case .Dialog: return "AXGroup", "AXApplicationDialog"
	case .Application: return "AXGroup", "AXLandmarkApplication"
	case .Article: return "AXGroup", "AXDocumentArticle"
	case .Document: return "AXGroup", "AXDocument"
	case .Note: return "AXGroup", "AXDocumentNote"
	case .Code: return "AXGroup", "AXCodeStyleGroup"
	case .Log: return "AXGroup", "AXApplicationLog"
	case .Status: return "AXGroup", "AXApplicationStatus"
	case .Timer: return "AXGroup", "AXApplicationTimer"
	case .Banner: return "AXGroup", "AXLandmarkBanner"
	case .Complementary: return "AXGroup", "AXLandmarkComplementary"
	case .Contentinfo: return "AXGroup", "AXLandmarkContentInfo"
	case .Form: return "AXGroup", "AXLandmarkForm"
	case .Main: return "AXGroup", "AXLandmarkMain"
	case .Navigation: return "AXGroup", "AXLandmarkNavigation"
	case .Region: return "AXGroup", "AXLandmarkRegion"
	case .Search: return "AXGroup", "AXLandmarkSearch"
	case .Tooltip: return "AXGroup", "AXUserInterfaceTooltip"
	case .Tabpanel: return "AXGroup", "AXTabPanel"
	case .Button:
		if a.pressed != .Undefined do return "AXCheckBox", "AXToggle"
		return "AXPopUpButton" if popup else "AXButton", ""
	case .Checkbox: return "AXCheckBox", ""
	case .Switch: return "AXCheckBox", "AXSwitch"
	case .Radio: return "AXRadioButton", ""
	case .Tab: return "AXRadioButton", "AXTabButton"
	case .Tablist: return "AXTabGroup", ""
	case .Link: return "AXLink", ""
	case .Img: return "AXImage", ""
	case .Heading: return "AXHeading", ""
	case .Text, .Option: return "AXStaticText", ""
	case .List: return "AXList", "AXContentList"
	case .Listbox: return "AXList", ""
	case .Menu: return "AXMenu", ""
	case .Menubar: return "AXMenuBar", ""
	case .Menuitem, .Menuitemcheckbox, .Menuitemradio: return "AXMenuItem", ""
	case .Tree: return "AXOutline", ""
	case .Treeitem: return "AXRow", "AXOutlineRow"
	case .Table, .Grid, .Treegrid: return "AXTable", ""
	case .Row: return "AXRow", "AXTableRow"
	case .Cell, .Gridcell, .Columnheader, .Rowheader: return "AXCell", ""
	case .Scrollbar: return "AXScrollBar", ""
	case .Separator: return "AXSplitter", ""
	case .Slider: return "AXSlider", ""
	case .Spinbutton: return "AXIncrementor", ""
	case .Progressbar: return "AXProgressIndicator", ""
	case .Toolbar: return "AXToolbar", ""
	case .Combobox: return "AXComboBox" if .Has_Text in a.states else "AXPopUpButton", ""
	case .Searchbox: return "AXTextField", "AXSearchField"
	case .Textbox:
		if .Password in a.states do return "AXTextField", "AXSecureTextField"
		return "AXTextArea" if .Multiline in a.states else "AXTextField", ""
	}
	return "AXGroup", ""
}

@(private = "file")
is_table_role :: proc(role: Accessible_Role) -> bool { return role == .Tree || role == .Treegrid || role == .Table || role == .Grid }

@(private = "file")
number_of :: proc(state: Tristate) -> id {
	return ns_int(1 if state == .True else 2 if state == .Mixed else 0)
}

// Optional attributes that are only offered where they mean something. Everything not in the list is decided by its kind below.
@(private = "file")
Rule :: enum u8 {
	Text, Text_Set, Selected, Selectable, Expanded, Row, Outline_Row, Table, Container, Value, Value_Set, Range, Slider, Press, Menu, Cell,
	Placeholder, Modal, Orientation, Focus_Set, Shared, Required, Url,
}

@(private = "file")
RULES := [?]struct { name: cstring, rule: Rule } {
	{"accessibilityNumberOfCharacters", .Text}, {"accessibilitySelectedText", .Text}, {"accessibilitySelectedTextRange", .Text},
	{"accessibilitySelectedTextRanges", .Text}, {"accessibilityVisibleCharacterRange", .Text}, {"accessibilityInsertionPointLineNumber", .Text},
	{"accessibilityStringForRange:", .Text}, {"accessibilityAttributedStringForRange:", .Text}, {"accessibilityRangeForLine:", .Text},
	{"accessibilityLineForIndex:", .Text}, {"accessibilityRangeForIndex:", .Text}, {"accessibilityRangeForPosition:", .Text},
	{"accessibilityFrameForRange:", .Text}, {"accessibilityStyleRangeForIndex:", .Text},
	{"setAccessibilitySelectedText:", .Text_Set}, {"setAccessibilitySelectedTextRange:", .Text},
	{"isAccessibilitySelected", .Selected}, {"setAccessibilitySelected:", .Selectable},
	{"isAccessibilityExpanded", .Expanded}, {"setAccessibilityExpanded:", .Expanded},
	{"accessibilityIndex", .Row}, {"isAccessibilityDisclosed", .Outline_Row}, {"setAccessibilityDisclosed:", .Outline_Row},
	{"accessibilityDisclosureLevel", .Outline_Row}, {"accessibilityDisclosedRows", .Outline_Row}, {"accessibilityDisclosedByRow", .Outline_Row},
	{"accessibilityRows", .Table}, {"accessibilityVisibleRows", .Table}, {"accessibilitySelectedRows", .Table}, {"accessibilityRowCount", .Table},
	{"accessibilityColumnCount", .Table}, {"accessibilityColumnHeaderUIElements", .Table}, {"accessibilitySelectedChildren", .Container},
	{"accessibilityValue", .Value}, {"setAccessibilityValue:", .Value_Set}, {"accessibilityValueDescription", .Range},
	{"accessibilityMinValue", .Range}, {"accessibilityMaxValue", .Range},
	{"accessibilityPerformIncrement", .Slider}, {"accessibilityPerformDecrement", .Slider},
	{"accessibilityPerformPress", .Press}, {"accessibilityPerformShowMenu", .Menu},
	{"accessibilityRowIndexRange", .Cell}, {"accessibilityColumnIndexRange", .Cell},
	{"accessibilityPlaceholderValue", .Placeholder}, {"isAccessibilityModal", .Modal}, {"accessibilityPerformCancel", .Modal},
	{"accessibilityOrientation", .Orientation}, {"setAccessibilityFocused:", .Focus_Set}, {"accessibilitySharedFocusElements", .Shared},
	{"isAccessibilityRequired", .Required}, {"accessibilityURL", .Url},
}

@(private = "file")
rules: map[SEL]Rule

@(private = "file")
applies :: proc(a: ^Accessible, rule: Rule) -> bool {
	switch rule {
	case .Text: return .Has_Text in a.states
	case .Text_Set, .Value_Set: return .Has_Text in a.states && a.states & {.Read_Only, .Disabled} == {}
	case .Selected: return a.selected != .Undefined || a.role == .Option || a.role == .Row || a.role == .Treeitem
	case .Selectable: return .Pressable in a.states && (a.selected != .Undefined || a.role == .Option || a.role == .Row || a.role == .Treeitem)
	case .Expanded: return a.expanded != .Undefined && a.role != .Treeitem
	case .Row: return a.role == .Row || a.role == .Treeitem
	case .Outline_Row: return a.role == .Treeitem
	case .Table: return is_table_role(a.role)
	case .Container:
		return a.role == .List || a.role == .Listbox || a.role == .Tablist || a.role == .Radiogroup || a.role == .Menu || a.role == .Combobox || .Has_Text in a.states
	case .Value:
		#partial switch a.role {
		case .Checkbox, .Switch, .Radio, .Tab, .Heading, .Text, .Option, .Combobox: return true
		case .Button: return a.pressed != .Undefined
		case .Menuitemcheckbox, .Menuitemradio: return true
		}
		return .Has_Text in a.states || .Has_Value in a.states
	case .Range: return .Has_Value in a.states
	case .Slider: return a.role == .Slider || a.role == .Spinbutton
	case .Press: return .Pressable in a.states
	case .Menu: return .Pressable in a.states || .Has_Text in a.states
	case .Cell: return a.column >= 0
	case .Placeholder, .Required: return .Has_Text in a.states
	case .Modal: return a.role == .Dialog || a.role == .Alertdialog
	case .Orientation:
		#partial switch a.role {
		case .List, .Listbox, .Tablist, .Toolbar, .Scrollbar, .Slider, .Separator, .Menu, .Menubar, .Radiogroup: return true
		}
		return false
	case .Focus_Set: return .Focusable in a.states
	case .Shared: return .Has_Text in a.states
	case .Url: return a.role == .Link
	}
	return true
}

@(private = "file")
selector_allowed :: proc "c" (self: id, cmd: SEL, asked: SEL) -> NS.BOOL {
	context = app.ctx
	if rule, known := rules[asked]; known {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c := enter(self)
		defer leave(c)
		return NS.BOOL(c.w != nil && applies(&c.a, rule))
	}
	super := super_of(self)
	return (cast(proc "c" (^Super, SEL, SEL) -> NS.BOOL)rawptr(objc_msgSendSuper))(&super, cmd, asked)
}

// ---- attributes ----

@(private = "file")
Get_Id :: #type proc(c: ^Call) -> id

// Most getters return an object: one callback for each kind, with the body as a parameter.
@(private = "file")
getter :: proc($body: Get_Id) -> rawptr {
	return rawptr(proc "c" (self: id, _: SEL) -> id {
		context = app.ctx
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c := enter(self)
		if c.w == nil do return nil
		defer leave(c)
		return body(&c)
	})
}

@(private = "file")
string_or_nil :: proc(c: ^Call, what: Accessible_String) -> id {
	s := c.src.text_of(c.src.data, c.node, what)
	return ns_string(s) if s != "" else nil
}

@(private = "file")
list :: proc(c: ^Call, relation: Accessible_Relation) -> id {
	return array_of(c.w, c.src.related(c.src.data, c.node, relation))
}

@(private = "file")
get_role :: proc(c: ^Call) -> id {
	role, _ := role_names(&c.a)
	return ns_string(role)
}
@(private = "file")
get_subrole :: proc(c: ^Call) -> id {
	_, subrole := role_names(&c.a)
	return ns_string(subrole) if subrole != "" else nil
}
@(private = "file")
get_role_description :: proc(c: ^Call) -> id {
	if s := string_or_nil(c, .Role_Description); s != nil do return s
	role, subrole := role_names(&c.a)
	return NSAccessibilityRoleDescription(ns_string(role), ns_string(subrole) if subrole != "" else nil)
}
@(private = "file")
get_label :: proc(c: ^Call) -> id {
	if c.a.role == .Text do return nil // it is the value
	return string_or_nil(c, .Name)
}
@(private = "file")
get_help :: proc(c: ^Call) -> id { return string_or_nil(c, .Description) }
@(private = "file")
get_identifier :: proc(c: ^Call) -> id { return string_or_nil(c, .Identifier) }
@(private = "file")
get_placeholder :: proc(c: ^Call) -> id { return string_or_nil(c, .Placeholder) }
@(private = "file")
get_url :: proc(c: ^Call) -> id {
	s := string_or_nil(c, .Url)
	return send(id, class("NSURL"), "URLWithString:", s) if s != nil else nil
}
@(private = "file")
get_value :: proc(c: ^Call) -> id {
	if .Has_Text in c.a.states do return ns_string16(c.src.text_slice(c.src.data, c.node, 0, max(int)))
	#partial switch c.a.role {
	case .Checkbox, .Switch, .Radio, .Menuitemcheckbox, .Menuitemradio: return number_of(c.a.checked)
	case .Tab: return number_of(c.a.selected)
	case .Button: return number_of(c.a.pressed) if c.a.pressed != .Undefined else nil
	case .Heading: return ns_int(c.a.level)
	case .Text, .Option: return ns_string(c.src.text_of(c.src.data, c.node, .Name))
	case .Combobox: return ns_string(c.src.text_of(c.src.data, c.node, .Value))
	}
	return ns_number(c.a.value) if .Has_Value in c.a.states else nil
}
@(private = "file")
get_value_description :: proc(c: ^Call) -> id { return string_or_nil(c, .Value) }
@(private = "file")
get_minimum :: proc(c: ^Call) -> id { return ns_number(c.a.minimum) }
@(private = "file")
get_maximum :: proc(c: ^Call) -> id { return ns_number(c.a.maximum) }
@(private = "file")
get_parent :: proc(c: ^Call) -> id {
	if p := element_of(c.w, c.src.parent(c.src.data, c.node)); p != nil do return p
	return NSAccessibilityUnignoredAncestor(c.w.view)
}
@(private = "file")
get_window :: proc(c: ^Call) -> id { return c.w.window }
@(private = "file")
get_children :: proc(c: ^Call) -> id { return list(c, .Children) }
@(private = "file")
get_rows :: proc(c: ^Call) -> id { return list(c, .Rows) }
@(private = "file")
get_visible_rows :: proc(c: ^Call) -> id {
	array := send(id, class("NSMutableArray"), "array")
	table := c.a.frame
	for n in c.src.related(c.src.data, c.node, .Rows) {
		row, ok := c.src.describe(c.src.data, n)
		if ok && row.frame.y + row.frame.h > table.y && row.frame.y < table.y + table.h do send(nil, array, "addObject:", element_of(c.w, n))
	}
	return array
}
@(private = "file")
get_selected :: proc(c: ^Call) -> id { return list(c, .Selected) }
@(private = "file")
get_column_headers :: proc(c: ^Call) -> id { return list(c, .Column_Headers) }
@(private = "file")
get_disclosed_rows :: proc(c: ^Call) -> id { return list(c, .Disclosed_Rows) }
@(private = "file")
get_disclosing_row :: proc(c: ^Call) -> id {
	rows := c.src.related(c.src.data, c.node, .Disclosing_Row)
	return element_of(c.w, rows[0]) if len(rows) > 0 else nil
}
@(private = "file")
get_selected_text :: proc(c: ^Call) -> id {
	t := c.src.text_info(c.src.data, c.node)
	return ns_string16(c.src.text_slice(c.src.data, c.node, t.start, t.end))
}
@(private = "file")
get_selected_ranges :: proc(c: ^Call) -> id {
	t := c.src.text_info(c.src.data, c.node)
	return ns_array(send(id, class("NSValue"), "valueWithRange:", range_of(t.start, t.end)))
}

@(private = "file")
Get_Bool :: #type proc(c: ^Call) -> bool
@(private = "file")
getter_bool :: proc($body: Get_Bool) -> rawptr {
	return rawptr(proc "c" (self: id, _: SEL) -> NS.BOOL {
		context = app.ctx
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c := enter(self)
		if c.w == nil do return false
		defer leave(c)
		return NS.BOOL(body(&c))
	})
}
@(private = "file")
is_there :: proc(c: ^Call) -> bool { return true }
@(private = "file")
is_enabled :: proc(c: ^Call) -> bool { return .Disabled not_in c.a.states }
@(private = "file")
is_focused :: proc(c: ^Call) -> bool { return .Focused in c.a.states }
@(private = "file")
is_selected :: proc(c: ^Call) -> bool { return c.a.selected == .True }
@(private = "file")
is_expanded :: proc(c: ^Call) -> bool { return c.a.expanded == .True }
@(private = "file")
is_modal :: proc(c: ^Call) -> bool { return .Modal in c.a.states }
@(private = "file")
is_required :: proc(c: ^Call) -> bool { return .Required in c.a.states }
@(private = "file")
do_press :: proc(c: ^Call) -> bool { return c.src.act(c.src.data, c.node, .Press) }
@(private = "file")
do_show_menu :: proc(c: ^Call) -> bool { return c.src.act(c.src.data, c.node, .Show_Menu) }
@(private = "file")
do_increment :: proc(c: ^Call) -> bool { return c.src.act(c.src.data, c.node, .Increment) }
@(private = "file")
do_decrement :: proc(c: ^Call) -> bool { return c.src.act(c.src.data, c.node, .Decrement) }
@(private = "file")
do_cancel :: proc(c: ^Call) -> bool { return c.src.act(c.src.data, c.node, .Cancel) }

@(private = "file")
Get_Int :: #type proc(c: ^Call) -> int
@(private = "file")
getter_int :: proc($body: Get_Int) -> rawptr {
	return rawptr(proc "c" (self: id, _: SEL) -> int {
		context = app.ctx
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c := enter(self)
		if c.w == nil do return 0
		defer leave(c)
		return body(&c)
	})
}
@(private = "file")
get_index :: proc(c: ^Call) -> int {
	if c.a.row >= 0 do return c.a.row
	if c.a.role == .Row && c.a.pos_in_set > 0 do return c.a.pos_in_set - 1
	parent := c.src.parent(c.src.data, c.node)
	if parent == 0 do return 0
	for n, i in c.src.related(c.src.data, parent, .Rows) do if n == c.node do return i
	return 0
}
@(private = "file")
get_level :: proc(c: ^Call) -> int { return max(c.a.level - 1, 0) }
@(private = "file")
get_row_count :: proc(c: ^Call) -> int {
	if c.a.row_count > 0 do return c.a.row_count
	rows := c.src.related(c.src.data, c.node, .Rows)
	if len(rows) > 0 && c.a.role != .Tree {
		first, _ := c.src.describe(c.src.data, rows[0])
		if first.set_size > 0 do return first.set_size
	}
	return len(rows)
}
@(private = "file")
get_column_count :: proc(c: ^Call) -> int {
	if c.a.column_count > 0 do return c.a.column_count
	most := 0
	for n in c.src.related(c.src.data, c.node, .Rows) do most = max(most, len(c.src.related(c.src.data, n, .Cells)))
	return max(most, 1)
}
@(private = "file")
get_orientation :: proc(c: ^Call) -> int {
	VERTICAL, HORIZONTAL :: 1, 2
	return VERTICAL if .Vertical in c.a.states else HORIZONTAL
}
@(private = "file")
get_length :: proc(c: ^Call) -> int { return c.src.text_info(c.src.data, c.node).length }
@(private = "file")
get_caret_line :: proc(c: ^Call) -> int {
	t := c.src.text_info(c.src.data, c.node)
	return c.src.text_line_at(c.src.data, c.node, t.start if t.backward else t.end)
}

@(private = "file")
range_of :: proc(start, end: int) -> NSRange { return {uint(max(start, 0)), uint(max(end - start, 0))} }

@(private = "file")
Get_Range :: #type proc(c: ^Call) -> NSRange
@(private = "file")
getter_range :: proc($body: Get_Range) -> rawptr {
	return rawptr(proc "c" (self: id, _: SEL) -> NSRange {
		context = app.ctx
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c := enter(self)
		if c.w == nil do return {NOT_FOUND, 0}
		defer leave(c)
		return body(&c)
	})
}
@(private = "file")
get_selected_range :: proc(c: ^Call) -> NSRange {
	t := c.src.text_info(c.src.data, c.node)
	return range_of(t.start, t.end)
}
@(private = "file")
get_visible_range :: proc(c: ^Call) -> NSRange {
	t := c.src.text_info(c.src.data, c.node)
	return range_of(t.visible_start, t.visible_end)
}
@(private = "file")
get_row_range :: proc(c: ^Call) -> NSRange { return {uint(max(c.a.row, 0)), 1} }
@(private = "file")
get_column_range :: proc(c: ^Call) -> NSRange { return {uint(max(c.a.column, 0)), 1} }

@(private = "file")
get_frame :: proc "c" (self: id, _: SEL) -> NSRect {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil do return {}
	defer leave(c)
	return to_screen(c.w, c.a.frame)
}

@(private = "file")
hit_test :: proc "c" (self: id, _: SEL, point: NSPoint) -> id {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil do return nil
	defer leave(c)
	if e := element_of(c.w, c.src.hit(c.src.data, from_screen(c.w, point))); e != nil do return e
	return self
}

@(private = "file")
focused_element :: proc "c" (self: id, _: SEL) -> id {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil do return nil
	defer leave(c)
	return element_of(c.w, c.src.focus(c.src.data))
}

// ---- setters ----

@(private = "file")
set_focused :: proc "c" (self: id, _: SEL, on: NS.BOOL) {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil do return
	defer leave(c)
	if on do c.src.act(c.src.data, c.node, .Focus)
}

@(private = "file")
set_selected :: proc "c" (self: id, _: SEL, on: NS.BOOL) {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil do return
	defer leave(c)
	if on && c.a.selected != .True do c.src.act(c.src.data, c.node, .Press)
}

@(private = "file")
set_expanded :: proc "c" (self: id, _: SEL, on: NS.BOOL) {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil do return
	defer leave(c)
	if c.a.expanded != .Undefined && (c.a.expanded == .True) != bool(on) do c.src.act(c.src.data, c.node, .Press)
}

@(private = "file")
replace_text :: proc(self, value: id, all: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil do return
	defer leave(c)
	if .Has_Text in c.a.states && (is_kind(value, "NSString") || is_kind(value, "NSAttributedString")) do c.src.text_replace(c.src.data, c.node, string16_from_ns(value), all)
}
@(private = "file")
set_value :: proc "c" (self: id, _: SEL, value: id) {
	context = app.ctx
	replace_text(self, value, true)
}
@(private = "file")
set_selected_text :: proc "c" (self: id, _: SEL, value: id) {
	context = app.ctx
	replace_text(self, value, false)
}

@(private = "file")
set_selected_range :: proc "c" (self: id, _: SEL, range: NSRange) {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil || range.location >= NOT_FOUND || range.length >= NOT_FOUND do return
	defer leave(c)
	if .Has_Text in c.a.states do c.src.text_select(c.src.data, c.node, int(range.location), int(range.location) + int(range.length))
}

// ---- text by range ----

@(private = "file")
string_in :: proc(self: id, range: NSRange) -> id {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil do return nil
	defer leave(c)
	if .Has_Text not_in c.a.states || range.location > uint(c.src.text_info(c.src.data, c.node).length) do return nil
	start := int(range.location)
	return ns_string16(c.src.text_slice(c.src.data, c.node, start, start + int(min(range.length, uint(max(i32))))))
}
@(private = "file")
string_for_range :: proc "c" (self: id, _: SEL, range: NSRange) -> id {
	context = app.ctx
	return string_in(self, range)
}
@(private = "file")
attributed_string_for_range :: proc "c" (self: id, _: SEL, range: NSRange) -> id {
	context = app.ctx
	s := string_in(self, range)
	if s == nil do return nil
	return send(id, send(id, send(id, class("NSAttributedString"), "alloc"), "initWithString:", s), "autorelease")
}

@(private = "file")
range_for_line :: proc "c" (self: id, _: SEL, line: int) -> NSRange {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil || .Has_Text not_in c.a.states do return {NOT_FOUND, 0}
	defer leave(c)
	start, end, ok := c.src.text_line(c.src.data, c.node, line)
	return range_of(start, end) if ok else {NOT_FOUND, 0}
}

@(private = "file")
line_for_index :: proc "c" (self: id, _: SEL, index: int) -> int {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil || .Has_Text not_in c.a.states do return 0
	defer leave(c)
	return c.src.text_line_at(c.src.data, c.node, index)
}

// The whole character at an offset, also when it takes two units.
@(private = "file")
range_for_index :: proc "c" (self: id, _: SEL, index: int) -> NSRange {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil || .Has_Text not_in c.a.states || index < 0 do return {NOT_FOUND, 0}
	defer leave(c)
	first := max(index - 32, 0)
	s := c.src.text_slice(c.src.data, c.node, first, index + 32)
	if index - first >= len(s) do return {uint(min(index, first + len(s))), 0}
	r := send(NSRange, ns_string16(s), "rangeOfComposedCharacterSequenceAtIndex:", uint(index - first))
	return {r.location + uint(first), r.length}
}

@(private = "file")
range_for_position :: proc "c" (self: id, _: SEL, point: NSPoint) -> NSRange {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil || .Has_Text not_in c.a.states do return {NOT_FOUND, 0}
	defer leave(c)
	offset, ok := c.src.text_offset_at(c.src.data, c.node, from_screen(c.w, point))
	if !ok do return {NOT_FOUND, 0}
	return range_for_index(self, nil, offset)
}

@(private = "file")
frame_for_range :: proc "c" (self: id, _: SEL, range: NSRange) -> NSRect {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil || .Has_Text not_in c.a.states || range.location >= NOT_FOUND do return {}
	defer leave(c)
	r, ok := c.src.text_bounds(c.src.data, c.node, int(range.location), int(range.location) + int(min(range.length, uint(max(i32)))))
	return to_screen(c.w, r) if ok else {}
}

// All text has one style, as far as clients know.
@(private = "file")
style_range :: proc "c" (self: id, _: SEL, index: int) -> NSRange {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil || .Has_Text not_in c.a.states do return {NOT_FOUND, 0}
	defer leave(c)
	return {0, uint(c.src.text_info(c.src.data, c.node).length)}
}

// ---- names without a method in the protocol ----

@(private = "file")
ACTIONS := [?]struct { name: string, action: Accessible_Action } {
	{"AXPress", .Press}, {"AXShowMenu", .Show_Menu}, {"AXIncrement", .Increment}, {"AXDecrement", .Decrement}, {"AXCancel", .Cancel},
	{"AXScrollToVisible", .Scroll_Into_View}, // the reason for these methods: the protocol lacks it before macOS 26
}

@(private = "file")
offers :: proc(a: ^Accessible, action: Accessible_Action) -> bool {
	#partial switch action {
	case .Press: return applies(a, .Press)
	case .Show_Menu: return applies(a, .Menu)
	case .Increment, .Decrement: return applies(a, .Slider)
	case .Cancel: return applies(a, .Modal)
	}
	return true
}

@(private = "file")
get_actions :: proc(c: ^Call) -> id {
	names := send(id, class("NSMutableArray"), "array")
	for a in ACTIONS do if offers(&c.a, a.action) do send(nil, names, "addObject:", ns_string(a.name))
	return names
}

@(private = "file")
action_description :: proc "c" (self: id, _: SEL, action: id) -> id {
	context = app.ctx
	return NSAccessibilityActionDescription(action)
}

@(private = "file")
perform_action :: proc "c" (self: id, _: SEL, action: id) {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := enter(self)
	if c.w == nil do return
	defer leave(c)
	name := string_from_ns(action)
	for a in ACTIONS do if a.name == name && offers(&c.a, a.action) do c.src.act(c.src.data, c.node, a.action)
}

// "3 of 120" in a list that only has elements for a part of its rows: browsers have attributes for it, which VoiceOver reads.
@(private = "file")
attribute_names :: proc "c" (self: id, cmd: SEL) -> id {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	super := super_of(self)
	names := (cast(proc "c" (^Super, SEL) -> id)rawptr(objc_msgSendSuper))(&super, cmd)
	c := enter(self)
	if c.w == nil || names == nil do return names
	defer leave(c)
	if c.a.pos_in_set > 0 do names = send(id, names, "arrayByAddingObject:", ns_string("AXARIAPosInSet"))
	if c.a.set_size > 0 do names = send(id, names, "arrayByAddingObject:", ns_string("AXARIASetSize"))
	if .Invalid in c.a.states do names = send(id, names, "arrayByAddingObject:", ns_string("AXInvalid"))
	if c.src.text_of(c.src.data, c.node, .Keys) != "" do names = send(id, names, "arrayByAddingObject:", ns_string("AXKeyShortcutsValue"))
	return names
}

@(private = "file")
attribute_value :: proc "c" (self: id, cmd: SEL, name: id) -> id {
	context = app.ctx
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	switch string_from_ns(name) {
	case "AXARIAPosInSet", "AXARIASetSize", "AXInvalid", "AXKeyShortcutsValue":
		c := enter(self)
		if c.w == nil do return nil
		defer leave(c)
		switch string_from_ns(name) {
		case "AXARIAPosInSet": return ns_int(c.a.pos_in_set) if c.a.pos_in_set > 0 else nil
		case "AXARIASetSize": return ns_int(c.a.set_size) if c.a.set_size > 0 else nil
		case "AXInvalid": return ns_string("true" if .Invalid in c.a.states else "false")
		}
		return string_or_nil(&c, .Keys)
	}
	super := super_of(self)
	return (cast(proc "c" (^Super, SEL, id) -> id)rawptr(objc_msgSendSuper))(&super, cmd, name)
}

// ---- the class ----

@(private = "file")
register_element_class :: proc() {
	rules = make(map[SEL]Rule, len(RULES) * 2, app.ctx.allocator)
	for r in RULES do rules[selector(r.name)] = r.rule
	RECT, RANGE, POINT :: "{CGRect={CGPoint=dd}{CGSize=dd}}", "{_NSRange=QQ}", "{CGPoint=dd}"
	element_class = make_class("HypercodeAccessibilityElement", "NSAccessibilityElement", {}, {
		{"isAccessibilitySelectorAllowed:", rawptr(selector_allowed), "B@::"},
		{"accessibilityAttributeNames", rawptr(attribute_names), "@@:"},
		{"accessibilityAttributeValue:", rawptr(attribute_value), "@@:@"},
		{"accessibilityActionNames", getter(get_actions), "@@:"},
		{"accessibilityActionDescription:", rawptr(action_description), "@@:@"},
		{"accessibilityPerformAction:", rawptr(perform_action), "v@:@"},

		{"isAccessibilityElement", getter_bool(is_there), "B@:"},
		{"accessibilityRole", getter(get_role), "@@:"},
		{"accessibilitySubrole", getter(get_subrole), "@@:"},
		{"accessibilityRoleDescription", getter(get_role_description), "@@:"},
		{"accessibilityLabel", getter(get_label), "@@:"},
		{"accessibilityHelp", getter(get_help), "@@:"},
		{"accessibilityIdentifier", getter(get_identifier), "@@:"},
		{"accessibilityURL", getter(get_url), "@@:"},
		{"accessibilityFrame", rawptr(get_frame), RECT + "@:"},
		{"accessibilityHitTest:", rawptr(hit_test), "@@:" + POINT},
		{"accessibilityFocusedUIElement", rawptr(focused_element), "@@:"},

		{"accessibilityParent", getter(get_parent), "@@:"},
		{"accessibilityWindow", getter(get_window), "@@:"},
		{"accessibilityTopLevelUIElement", getter(get_window), "@@:"},
		{"accessibilityChildren", getter(get_children), "@@:"},
		{"accessibilityChildrenInNavigationOrder", getter(get_children), "@@:"},
		{"accessibilitySelectedChildren", getter(get_selected), "@@:"},
		{"accessibilitySharedFocusElements", getter(get_selected), "@@:"},

		{"accessibilityValue", getter(get_value), "@@:"},
		{"setAccessibilityValue:", rawptr(set_value), "v@:@"},
		{"accessibilityValueDescription", getter(get_value_description), "@@:"},
		{"accessibilityMinValue", getter(get_minimum), "@@:"},
		{"accessibilityMaxValue", getter(get_maximum), "@@:"},
		{"accessibilityPlaceholderValue", getter(get_placeholder), "@@:"},
		{"accessibilityOrientation", getter_int(get_orientation), "q@:"},

		{"isAccessibilityEnabled", getter_bool(is_enabled), "B@:"},
		{"isAccessibilityFocused", getter_bool(is_focused), "B@:"},
		{"setAccessibilityFocused:", rawptr(set_focused), "v@:B"},
		{"isAccessibilitySelected", getter_bool(is_selected), "B@:"},
		{"setAccessibilitySelected:", rawptr(set_selected), "v@:B"},
		{"isAccessibilityExpanded", getter_bool(is_expanded), "B@:"},
		{"setAccessibilityExpanded:", rawptr(set_expanded), "v@:B"},
		{"isAccessibilityModal", getter_bool(is_modal), "B@:"},
		{"isAccessibilityRequired", getter_bool(is_required), "B@:"},

		{"accessibilityRows", getter(get_rows), "@@:"},
		{"accessibilityVisibleRows", getter(get_visible_rows), "@@:"},
		{"accessibilitySelectedRows", getter(get_selected), "@@:"},
		{"accessibilityColumnHeaderUIElements", getter(get_column_headers), "@@:"},
		{"accessibilityRowCount", getter_int(get_row_count), "q@:"},
		{"accessibilityColumnCount", getter_int(get_column_count), "q@:"},
		{"accessibilityIndex", getter_int(get_index), "q@:"},
		{"accessibilityRowIndexRange", getter_range(get_row_range), RANGE + "@:"},
		{"accessibilityColumnIndexRange", getter_range(get_column_range), RANGE + "@:"},
		{"isAccessibilityDisclosed", getter_bool(is_expanded), "B@:"},
		{"setAccessibilityDisclosed:", rawptr(set_expanded), "v@:B"},
		{"accessibilityDisclosureLevel", getter_int(get_level), "q@:"},
		{"accessibilityDisclosedRows", getter(get_disclosed_rows), "@@:"},
		{"accessibilityDisclosedByRow", getter(get_disclosing_row), "@@:"},

		{"accessibilityPerformPress", getter_bool(do_press), "B@:"},
		{"accessibilityPerformShowMenu", getter_bool(do_show_menu), "B@:"},
		{"accessibilityPerformIncrement", getter_bool(do_increment), "B@:"},
		{"accessibilityPerformDecrement", getter_bool(do_decrement), "B@:"},
		{"accessibilityPerformCancel", getter_bool(do_cancel), "B@:"},

		{"accessibilityNumberOfCharacters", getter_int(get_length), "q@:"},
		{"accessibilitySelectedText", getter(get_selected_text), "@@:"},
		{"setAccessibilitySelectedText:", rawptr(set_selected_text), "v@:@"},
		{"accessibilitySelectedTextRange", getter_range(get_selected_range), RANGE + "@:"},
		{"setAccessibilitySelectedTextRange:", rawptr(set_selected_range), "v@:" + RANGE},
		{"accessibilitySelectedTextRanges", getter(get_selected_ranges), "@@:"},
		{"accessibilityVisibleCharacterRange", getter_range(get_visible_range), RANGE + "@:"},
		{"accessibilityInsertionPointLineNumber", getter_int(get_caret_line), "q@:"},
		{"accessibilityStringForRange:", rawptr(string_for_range), "@@:" + RANGE},
		{"accessibilityAttributedStringForRange:", rawptr(attributed_string_for_range), "@@:" + RANGE},
		{"accessibilityRangeForLine:", rawptr(range_for_line), RANGE + "@:q"},
		{"accessibilityLineForIndex:", rawptr(line_for_index), "q@:q"},
		{"accessibilityRangeForIndex:", rawptr(range_for_index), RANGE + "@:q"},
		{"accessibilityRangeForPosition:", rawptr(range_for_position), RANGE + "@:" + POINT},
		{"accessibilityFrameForRange:", rawptr(frame_for_range), RECT + "@:" + RANGE},
		{"accessibilityStyleRangeForIndex:", rawptr(style_range), RANGE + "@:q"},
	})
}

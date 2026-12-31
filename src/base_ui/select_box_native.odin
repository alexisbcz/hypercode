// Ported from vscode/src/vs/base/browser/ui/selectBox/selectBoxNative.ts (MIT): the popup is a menu of the system.
package base_ui

import "hc:base"
import "hc:dom"
import "hc:gfx"

// An open menu. It outlives a box that goes away first.
@(private = "file")
Popup :: struct {
	owner: ^Select_Box_Native,
}

Select_Box_Native :: struct {
	control:       Select_Control,
	on_did_select: base.Emitter(Select_Data),
	selected:      int,
	styles:        Select_Box_Styles,
	popup:         rawptr, // ^Popup, while the menu is open
}

select_box_native_create :: proc(
	doc: ^dom.Document,
	options: []Select_Option_Item,
	selected: int,
	styles: Select_Box_Styles,
	select_box_options := Select_Box_Options{},
) -> ^Select_Box_Native {
	context.allocator = ui_heap()
	b := w_new(Select_Box_Native)
	b.styles = styles
	select_control_init(&b.control, doc, select_box_options)
	el := b.control.element
	dom.add_listener(el, .Mouse_Down, b, proc(data: rawptr, e: ^dom.Event) {
		if e.button == 0 do show_popup((^Select_Box_Native)(data))
	})
	dom.add_listener(el, .Click, b, proc(data: rawptr, e: ^dom.Event) {event_helper_stop(e)})
	dom.add_listener(el, .Key_Down, b, proc(data: rawptr, e: ^dom.Event) {
		event := standard_keyboard_event(e)
		show := false
		if base.IS_MACINTOSH do show = event.key_code == .Down_Arrow || event.key_code == .Up_Arrow || event.key_code == .Space
		else do show = event.key_code == .Down_Arrow && event.alt_key || event.key_code == .Space || event.key_code == .Enter
		if !show do return
		// Do not propagate it: it would run the action of an action bar.
		event_helper_stop(e)
		show_popup((^Select_Box_Native)(data))
	})
	select_box_native_set_options(b, options, selected)
	return b
}

select_box_native_destroy :: proc(b: ^Select_Box_Native) {
	if b.popup != nil {
		(^Popup)(b.popup).owner = nil
		b.popup = nil
		gfx.menu_popup_close()
	}
	select_control_destroy(&b.control)
	base.emitter_destroy(&b.on_did_select)
	w_free_later(b)
}

@(private = "file")
show_popup :: proc(b: ^Select_Box_Native) {
	el := b.control.element
	window := (^gfx.Window)(el.doc.host.data)
	if b.popup != nil || window == nil || len(b.control.options) == 0 || select_control_is_disabled(&b.control) do return
	items := make([]gfx.Menu_Item, len(b.control.options), context.temp_allocator)
	for o, i in b.control.options {
		if o.is_separator {
			items[i] = {role = .Separator}
			continue
		}
		items[i] = {id = i, title = o.text, disabled = o.is_disabled, checked = i == b.selected}
	}
	popup := w_new(Popup)
	popup.owner = b
	b.popup = popup
	dom.focus(el)
	dom.set_attribute(el, "aria-expanded", "true")
	rect := dom.get_bounding_client_rect(el)
	gfx.menu_popup(window, items, {f32(rect.x), f32(rect.y + rect.h + 2)}, popup, proc(data: rawptr, id: int, selected: bool) {
		self := (^Popup)(data)
		box := self.owner
		free(self, ui_heap())
		if box == nil do return
		box.popup = nil
		dom.set_attribute(box.control.element, "aria-expanded", "false")
		if !selected || id == box.selected || id >= len(box.control.options) do return
		select_box_native_select(box, id)
		base.fire(&box.on_did_select, Select_Data{box.control.options[id].text, id})
	})
}

select_box_native_set_options :: proc(b: ^Select_Box_Native, options: []Select_Option_Item, selected: Maybe(int) = nil) {
	if !select_options_equal(b.control.options, options) {
		old := b.control.options
		b.control.options = select_options_clone(options)
		select_options_destroy(old)
		select_control_show(&b.control, b.selected)
	}
	if index, ok := selected.?; ok do select_box_native_select(b, index)
}

select_box_native_select :: proc(b: ^Select_Box_Native, index: int) {
	count := len(b.control.options)
	if count == 0 do b.selected = 0
	else if index >= 0 do b.selected = min(index, count - 1) // the end of the list can make the client out of sync with the box
	else if b.selected < 0 do b.selected = 0
	select_control_show(&b.control, b.selected)
	select_control_set_title(&b.control, b.control.options[b.selected].text if b.selected < count else "")
}

select_box_native_render :: proc(b: ^Select_Box_Native, container: ^dom.Element) {
	dom.add_class(container, "select-container")
	dom.append_child(container, b.control.element)
	select_control_style(&b.control, &b.styles)
}

select_box_native_style :: proc(b: ^Select_Box_Native, styles: Select_Box_Styles) {
	b.styles = styles
	select_control_style(&b.control, &b.styles)
}

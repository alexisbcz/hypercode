// Ported from vscode/src/vs/platform/quickinput/browser/quickInputUtils.ts (MIT)
package platform_ui

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"

@(private = "file")
icon_path_to_class: map[string]string // uri -> class, both owned

// The class of a rule that shows the icon. Made once for each icon.
@(private = "file")
get_icon_class :: proc(path: Quick_Icon_Path) -> string {
	if icon_path_to_class.allocator.procedure == nil do icon_path_to_class.allocator = heap()
	key := base.uri_to_string(path.dark, allocator = context.temp_allocator)
	if class, ok := icon_path_to_class[key]; ok do return class
	class := fmt.aprintf("quick-input-button-icon-%d", len(icon_path_to_class) + 1, allocator = heap())
	icon_path_to_class[clone(key)] = class
	rule :: proc(class: string, uri: base.Uri) -> string {
		return fmt.tprintf("background-image: %s", base_ui.as_css_url(uri, context.temp_allocator))
	}
	base_ui.create_css_rule(fmt.tprintf(".%s, .hc-light .%s", class, class), rule(class, path.light.? or_else path.dark))
	base_ui.create_css_rule(fmt.tprintf(".vs-dark .%s, .hc-black .%s", class, class), rule(class, path.dark))
	return class
}

// The actions for the buttons of one place. They tell `trigger` about clicks.
@(private)
Quick_Button_Actions :: struct {
	data:               rawptr,
	trigger:            proc(data: rawptr, button: ^Quick_Input_Button),
	all:                [dynamic]^Quick_Button_Action,
	primary, secondary: [dynamic]^base.Action,
}

@(private = "file")
Quick_Button_Action :: struct {
	using action: base.Action, // first field
	owner:        ^Quick_Button_Actions, // nil when replaced
	button:       ^Quick_Input_Button,
	toggled:      base.Disposable,
}

@(private)
quick_button_actions_init :: proc(a: ^Quick_Button_Actions, data: rawptr, trigger: proc(data: rawptr, button: ^Quick_Input_Button)) {
	a.data, a.trigger = data, trigger
	a.all.allocator, a.primary.allocator, a.secondary.allocator = heap(), heap(), heap()
}

// Whatever shows the old actions must have let go of them. A running action ends first.
@(private)
quick_button_actions_clear :: proc(a: ^Quick_Button_Actions) {
	for action in a.all {
		action.owner = nil
		base.dispose(&action.toggled)
		base.set_timeout(0, action, proc(data: rawptr) {
			action := (^Quick_Button_Action)(data)
			base.action_deinit(action)
			free(action, heap())
		})
	}
	clear(&a.all)
	clear(&a.primary)
	clear(&a.secondary)
}

@(private)
quick_button_actions_destroy :: proc(a: ^Quick_Button_Actions) {
	quick_button_actions_clear(a)
	delete(a.all)
	delete(a.primary)
	delete(a.secondary)
}

// Fills `primary` and `secondary`. Call quick_button_actions_clear before.
@(private)
quick_button_actions_set :: proc(a: ^Quick_Button_Actions, buttons: []^Quick_Input_Button, id_prefix: string) {
	for button, i in buttons {
		class := button.icon_class
		if path, ok := button.icon_path.?; ok && class == "" do class = get_icon_class(path)
		if button.always_visible do class = strings.concatenate({class, " always-visible"} if class != "" else {"always-visible"}, context.temp_allocator)
		label := button.label
		if label == "" && button.is_toggle do label = button.tooltip

		action := make_new(Quick_Button_Action)
		base.action_init(action, fmt.tprintf("%s-%d", id_prefix, i), label, class, data = action, callback = run)
		action.owner, action.button = a, button
		if button.is_toggle {
			action.checked = button.checked
			// The toggle of an action bar only changes the state of its action.
			action.toggled = base.subscribe(&action.on_did_change, action, proc(data: rawptr, e: base.Action_Change_Event) {
				if e.checked_changed do trigger((^Quick_Button_Action)(data))
			})
		} else {
			base.action_set_tooltip(action, button.tooltip)
		}
		append(&a.all, action)
		append(&a.secondary if button.secondary else &a.primary, action)
	}

	run :: proc(data: rawptr, _: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {
		action := (^Quick_Button_Action)(data)
		if action.button.is_toggle do action.checked = !(action.checked.? or_else false)
		trigger(action)
		return nil
	}
	trigger :: proc(action: ^Quick_Button_Action) {
		if action.owner == nil do return
		if action.button.is_toggle do action.button.checked = !action.button.checked
		action.owner.trigger(action.owner.data, action.button)
	}
}

// Text with icons and links. Links call `open`; their listeners go into `store`, which must be disposed before `data` goes away.
render_quick_input_description :: proc(
	description: string,
	container: ^dom.Element,
	data: rawptr,
	open: proc(data: rawptr, href: string),
	store: ^base.Disposable_Store,
) {
	Description_Link :: struct {
		data: rawptr,
		open: proc(data: rawptr, href: string),
		href: string,
	}
	dom.clear_children(container)
	tab_index := 0
	for node in base.parse_linked_text(description, context.temp_allocator) {
		if node.href == "" {
			base_ui.render_label_with_icons(container, utf16(node.label))
			continue
		}
		title := node.title
		if title == "" {
			title = node.href
			if strings.has_prefix(node.href, "command:") do title = fmt.tprintf("Click to execute command '%s'", node.href[len("command:"):])
		}
		anchor := base_ui.append_emmet(container, "a", {"href", node.href}, {"title", title})
		set_tab_index(anchor, tab_index)
		tab_index += 1
		append_text(anchor, node.label)
		dom.style_set(anchor, .Text_Decoration, "underline")

		link := make_new(Description_Link)
		link^ = {data, open, clone(node.href)}
		base.store_add(store, dom.add_listener(anchor, .Click, link, proc(data: rawptr, e: ^dom.Event) {
			base_ui.event_helper_stop(e, true)
			link := (^Description_Link)(data)
			link.open(link.data, link.href)
		}))
		base.store_add(store, dom.add_listener(anchor, .Key_Down, link, proc(data: rawptr, e: ^dom.Event) {
			k := base_ui.standard_keyboard_event(e)
			if !key_is(&k, .Space) && !key_is(&k, .Enter) do return
			base_ui.event_helper_stop(e, true)
			link := (^Description_Link)(data)
			link.open(link.data, link.href)
		}))
		base.store_add(store, base.to_disposable(link, proc(data: rawptr) {
			base.set_timeout(0, data, proc(data: rawptr) { // its listener may be running
				link := (^Description_Link)(data)
				drop(link.href)
				free(link, heap())
			})
		}))
	}
}

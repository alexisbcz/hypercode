// Ported from vscode/src/vs/platform/actions/browser/menuEntryActionViewItem.ts (MIT)
package platform_ui

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// #region Lists of actions

// The actions are borrowed from the groups, the separators belong to this struct. Free with primary_and_secondary_actions_destroy.
Primary_And_Secondary_Actions :: struct {
	primary:    [dynamic]^base.Action,
	secondary:  [dynamic]^base.Action,
	separators: base.Disposable_Store,
}

primary_and_secondary_actions_destroy :: proc(a: ^Primary_And_Secondary_Actions) {
	delete(a.primary)
	delete(a.secondary)
	base.store_destroy(&a.separators)
	a^ = {}
}

// Which group goes into the primary list. The zero value takes "navigation".
Primary_Group :: struct {
	group:      string,
	data:       rawptr,
	is_primary: proc(data: rawptr, group: string) -> bool, // optional; wins
}

// Whether to show the actions of a submenu instead of the submenu. `group_size` is the size of the list it is in.
Inline_Submenu :: struct {
	data:          rawptr,
	should_inline: proc(data: rawptr, action: ^base.Action, group: string, group_size: int) -> bool,
}

get_context_menu_actions :: proc(groups: []platform.Menu_Action_Group, primary_group := Primary_Group{}) -> Primary_And_Secondary_Actions {
	return fill_in_actions(groups, primary_group, {}, false, false)
}

// Everything is in `primary`.
get_flat_context_menu_actions :: proc(groups: []platform.Menu_Action_Group, primary_group := Primary_Group{}) -> Primary_And_Secondary_Actions {
	return fill_in_actions(groups, primary_group, {}, false, true)
}

get_action_bar_actions :: proc(
	groups: []platform.Menu_Action_Group, primary_group := Primary_Group{}, inline := Inline_Submenu{}, use_separators_in_primary_actions := false,
) -> Primary_And_Secondary_Actions {
	return fill_in_actions(groups, primary_group, inline, use_separators_in_primary_actions, false)
}

// Everything is in `primary`.
get_flat_action_bar_actions :: proc(
	groups: []platform.Menu_Action_Group, primary_group := Primary_Group{}, inline := Inline_Submenu{}, use_separators_in_primary_actions := false,
) -> Primary_And_Secondary_Actions {
	return fill_in_actions(groups, primary_group, inline, use_separators_in_primary_actions, true)
}

@(private = "file")
is_primary_group :: proc(p: Primary_Group, group: string) -> bool {
	if p.is_primary != nil do return p.is_primary(p.data, group)
	return group == (p.group if p.group != "" else "navigation")
}

@(private = "file")
fill_in_actions :: proc(
	groups: []platform.Menu_Action_Group, primary_group: Primary_Group, inline: Inline_Submenu, use_separators_in_primary_actions, flat: bool,
) -> (out: Primary_And_Secondary_Actions) {
	Submenu_Info :: struct {
		group:  string,
		action: ^base.Action,
	}
	context.allocator = heap()
	out.primary = make([dynamic]^base.Action)
	out.secondary = make([dynamic]^base.Action)
	out.separators.items = make([dynamic]base.Disposable)
	submenus := make([dynamic]Submenu_Info, context.temp_allocator)

	for g in groups {
		primary := is_primary_group(primary_group, g.id)
		target := &out.primary if primary || flat else &out.secondary
		if len(target) > 0 && (!primary || use_separators_in_primary_actions) {
			separator := base.separator_create()
			base.store_add(&out.separators, base.to_disposable(separator, proc(data: rawptr) {base.action_destroy((^base.Action)(data))}))
			append(target, separator)
		}
		for action in g.actions {
			append(target, action)
			// keep submenu info for later inlining
			if action.kind == .Submenu do append(&submenus, Submenu_Info{g.id, action})
		}
	}

	// Ask the outside if a submenu should be inlined or not. Upstream remembers indexes, which are off after the first inlined
	// submenu; this looks for the action.
	if inline.should_inline == nil do return
	for s in submenus {
		target := &out.primary if flat || is_primary_group(primary_group, s.group) else &out.secondary
		if !inline.should_inline(inline.data, s.action, s.group, len(target)) do continue
		for a, i in target do if a == s.action {
			ordered_remove(target, i)
			inject_at(target, i, ..s.action.actions)
			break
		}
	}
	return
}

// #endregion
// #region Icons

@(private = "file")
set_menu_entry_icon :: proc(element: ^dom.Element, icon: Maybe(base.Uri), tint: bool) {
	dom.add_class(element, "icon")
	uri, ok := icon.?
	if !ok do return
	url := base_ui.as_css_url(icon, context.temp_allocator)
	path := strings.to_lower(uri.path, context.temp_allocator)
	// A mask of a remote image needs CORS upstream; there are no remote images here.
	if tint && strings.has_suffix(path, ".svg") && uri.scheme != "http" && uri.scheme != "https" {
		dom.add_class(element, "mask-icon")
		dom.style_set_property(element, "--menu-entry-icon-mask", url)
	} else {
		dom.style_set(element, .Background_Image, url)
	}
}

@(private = "file")
clear_menu_entry_icon :: proc(element: ^dom.Element) {
	dom.remove_class(element, "icon", "mask-icon")
	dom.style_remove(element, .Background_Image)
	dom.style_remove_property(element, "--menu-entry-icon-mask")
}

@(private = "file")
themed_icon_uri :: proc(s: ^platform.Services, icon: platform.Icon_Path) -> Maybe(base.Uri) {
	return icon.dark if platform.is_dark(platform.theme_service_get_color_theme(s.theme).type) else icon.light
}

// #endregion
// #region Menu_Entry_Action_View_Item

Menu_Entry_Action_View_Item_Options :: struct {
	draggable:                          bool,
	keybinding:                         string, // copied; "" = none
	hover_delegate:                     ^base_ui.Hover_Delegate,
	keybinding_not_rendered_with_label: bool,
	// Plays after the command succeeded, unless motion is reduced or the item is gone by then.
	click_animation:                    Maybe(base_ui.Click_Animation),
	data:                               rawptr, // for the callbacks
	should_trigger_click_animation:     proc(data: rawptr, ctx: rawptr) -> bool, // optional
	on_did_trigger_click_animation:     proc(data: rawptr), // optional
	// Only for text_only_menu_entry_action_view_item_create
	conversational:                     bool, // "Esc to dismiss" instead of "dismiss (Esc)"
	use_comma:                          bool,
}

// Shows a Menu_Item_Action, and its alternative command while Alt is held.
Menu_Entry_Action_View_Item :: struct {
	using action_item:  base_ui.Action_View_Item, // first field
	services:           ^platform.Services,
	context_keys:       ^platform.Context_Key_Service, // for keybindings
	entry_options:      Menu_Entry_Action_View_Item_Options,
	text_only:          bool,
	wants_alt_command:  bool,
	is_mouse_over:      bool,
	icon_classes:       string, // owned; on `label`
	has_image:          bool,
	theme_listener:     base.Disposable,
	animation:          base.Disposable, // waits for the end of the run
	animated_action:    ^base.Action,
	animation_ctx:      rawptr,
	animation_target:   base_ui.Animation_Target,
}

// `action` must be a Menu_Item_Action. `context_keys` nil: the root. Free with item->destroy().
menu_entry_action_view_item_create :: proc(
	action: ^base.Action, services: ^platform.Services, options := Menu_Entry_Action_View_Item_Options{}, context_keys: ^platform.Context_Key_Service = nil,
) -> ^Menu_Entry_Action_View_Item {
	item := make_new(Menu_Entry_Action_View_Item)
	menu_entry_action_view_item_init(item, action, services, options, context_keys)
	return item
}

menu_entry_action_view_item_init :: proc(
	item: ^Menu_Entry_Action_View_Item,
	action: ^base.Action,
	services: ^platform.Services,
	options := Menu_Entry_Action_View_Item_Options{},
	context_keys: ^platform.Context_Key_Service = nil,
) {
	m := platform.menu_item_action_of(action)
	assert(m != nil, "not an action of a menu")
	has_icon := action.class != "" || m.item.icon != nil
	base_ui.action_view_item_init(item, nil, action, {
		icon = has_icon,
		label = !has_icon,
		draggable = options.draggable,
		keybinding = options.keybinding,
		hover_delegate = options.hover_delegate,
		keybinding_not_rendered_with_label = options.keybinding_not_rendered_with_label,
	})
	item.services = services
	item.context_keys = context_keys if context_keys != nil else services.context_keys
	item.entry_options = options

	item.class.render = menu_entry_render
	item.class.on_click = proc(b: ^base_ui.Base_Action_View_Item, e: ^dom.Event, _: bool) {
		if e != nil {
			dom.prevent_default(e)
			dom.stop_propagation(e)
		}
		item := (^Menu_Entry_Action_View_Item)(b)
		if item.entry_options.click_animation != nil && item.element != nil do prepare_click_animation(item)
		base.action_runner_run(base_ui.base_action_view_item_get_action_runner(item), menu_entry_command_action(item), item.ctx)
	}
	item.class.update_label = menu_entry_update_label
	item.class.get_tooltip = menu_entry_get_tooltip
	item.class.update_class = proc(b: ^base_ui.Base_Action_View_Item) {
		item := (^Menu_Entry_Action_View_Item)(b)
		if item.options.icon do update_item_class(item)
	}
	item.class.destroy = proc(b: ^base_ui.Base_Action_View_Item) {
		menu_entry_action_view_item_deinit((^Menu_Entry_Action_View_Item)(b))
		free_later(b)
	}
}

// For the destroy procedure of a subclass.
menu_entry_action_view_item_deinit :: proc(item: ^Menu_Entry_Action_View_Item) {
	base.dispose(&item.theme_listener)
	base.dispose(&item.animation)
	drop(item.icon_classes)
	item.icon_classes = ""
	base_ui.action_view_item_deinit(item)
}

// The action, or its alternative while that is wanted.
menu_entry_command_action :: proc(item: ^Menu_Entry_Action_View_Item) -> ^base.Action {
	return item.action.alt if item.wants_alt_command && item.action.alt != nil else item.action
}

@(private = "file")
prepare_click_animation :: proc(item: ^Menu_Entry_Action_View_Item) {
	item.animated_action, item.animation_ctx = menu_entry_command_action(item), item.ctx
	item.animation_target = base_ui.capture_animation_target(item.element)
	base.dispose(&item.animation)
	runner := base_ui.base_action_view_item_get_action_runner(item)
	item.animation = base.subscribe(&runner.on_did_run, item, proc(data: rawptr, e: base.Run_Event) {
		item := (^Menu_Entry_Action_View_Item)(data)
		if e.action != item.animated_action do return
		base.dispose(&item.animation)
		o := &item.entry_options
		if e.error != nil || is_motion_reduced(item.services) do return
		if o.should_trigger_click_animation != nil && !o.should_trigger_click_animation(o.data, item.animation_ctx) do return
		icon: Maybe(base.Theme_Icon)
		if i, ok := platform.menu_item_action_of(item.action).item.icon.(base.Theme_Icon); ok do icon = i
		base_ui.trigger_click_animation(item.animation_target, o.click_animation.?, icon)
		if o.on_did_trigger_click_animation != nil do o.on_did_trigger_click_animation(o.data)
	})
}

@(private = "file")
menu_entry_render :: proc(b: ^base_ui.Base_Action_View_Item, container: ^dom.Element) {
	item := (^Menu_Entry_Action_View_Item)(b)
	context.allocator = heap()
	if item.text_only {
		item.options.label = true
		item.options.icon = false
	}
	base_ui.action_view_item_render(item, container)
	dom.add_class(container, "menu-entry")
	if item.options.icon do update_item_class(item)

	if item.action.alt != nil {
		update_alt_state :: proc(item: ^Menu_Entry_Action_View_Item) {
			keys := base_ui.modifier_key_emitter_get_instance().key_status
			alt := item.action.alt
			wants := alt != nil && alt.enabled && (!is_motion_reduced(item.services) || item.is_mouse_over) && (keys.alt_key || keys.shift_key && item.is_mouse_over)
			if wants == item.wants_alt_command do return
			item.wants_alt_command = wants
			item->update_label()
			item->update_tooltip()
			item->update_class()
		}
		base.store_add(&item.store, base.subscribe(&base_ui.modifier_key_emitter_get_instance().on_change, item, proc(data: rawptr, _: base_ui.Modifier_Key_Status) {
			update_alt_state((^Menu_Entry_Action_View_Item)(data))
		}))
		base.store_add(&item.store, dom.add_listener(container, .Mouse_Leave, item, proc(data: rawptr, _: ^dom.Event) {
			item := (^Menu_Entry_Action_View_Item)(data)
			item.is_mouse_over = false
			update_alt_state(item)
		}))
		base.store_add(&item.store, dom.add_listener(container, .Mouse_Enter, item, proc(data: rawptr, _: ^dom.Event) {
			item := (^Menu_Entry_Action_View_Item)(data)
			item.is_mouse_over = true
			update_alt_state(item)
		}))
		update_alt_state(item)
	}
	if item.text_only {
		dom.add_class(container, "text-only")
		dom.toggle_class(container, "use-comma", item.entry_options.use_comma)
	}
}

@(private = "file")
menu_entry_update_label :: proc(b: ^base_ui.Base_Action_View_Item) {
	item := (^Menu_Entry_Action_View_Item)(b)
	if item.label == nil do return
	if item.text_only {
		if k := lookup_keybinding(item.services, item.action.id, item.context_keys); k != nil {
			keys := symbol_print_enter(resolved_keybinding_label(k^))
			text := fmt.tprintf("%s to %s", keys, item.action.label) if item.entry_options.conversational else fmt.tprintf("%s (%s)", item.action.label, keys)
			dom.set_text_utf8(item.label, text)
			return
		}
	}
	if item.options.label.? or_else true do dom.set_text_utf8(item.label, menu_entry_command_action(item).label)
}

@(private = "file")
menu_entry_get_tooltip :: proc(b: ^base_ui.Base_Action_View_Item) -> string {
	item := (^Menu_Entry_Action_View_Item)(b)
	command := menu_entry_command_action(item)
	with_keys :: proc(item: ^Menu_Entry_Action_View_Item, a: ^base.Action) -> string {
		text := a.tooltip if a.tooltip != "" else a.label
		return platform.keybinding_service_append_keybinding(item.services.keybindings, text, a.id, item.context_keys, false, context.temp_allocator)
	}
	title := with_keys(item, command)
	if alt := item.action.alt; !item.wants_alt_command && alt != nil && alt.enabled {
		title = fmt.tprintf("%s\n[%s] %s", title, base.ui_label_provider.modifier_labels[base.OS].alt_key, with_keys(item, alt))
	}
	return title
}

@(private = "file")
clear_item_class :: proc(item: ^Menu_Entry_Action_View_Item) {
	if item.label != nil {
		if item.icon_classes != "" do dom.remove_class(item.label, item.icon_classes)
		if item.has_image do clear_menu_entry_icon(item.label)
	}
	item.has_image = false
	drop(item.icon_classes)
	item.icon_classes = ""
	base.dispose(&item.theme_listener)
}

@(private = "file")
update_item_class :: proc(item: ^Menu_Entry_Action_View_Item) {
	clear_item_class(item)
	if item.element == nil || item.label == nil do return
	command := platform.menu_item_action_of(menu_entry_command_action(item))
	if command == nil do return
	icon := command.item.icon
	if (command.checked.? or_else false) && command.item.toggled.icon != nil do icon = command.item.toggled.icon
	switch i in icon {
	case base.Theme_Icon:
		item.icon_classes = base.theme_icon_as_class_name(i, heap())
		dom.add_class(item.label, item.icon_classes)
	case platform.Icon_Path:
		item.has_image = true
		set_menu_entry_icon(item.label, themed_icon_uri(item.services, i), i.tint)
		// refresh when the theme changes in case we go between dark <-> light
		item.theme_listener = base.subscribe(&item.services.theme.on_did_color_theme_change, item, proc(data: rawptr, _: ^platform.Color_Theme) {
			item := (^Menu_Entry_Action_View_Item)(data)
			item->update_class()
		})
	}
}

// Shows the label with its keybinding, without an icon. Free with item->destroy().
text_only_menu_entry_action_view_item_create :: proc(
	action: ^base.Action, services: ^platform.Services, options := Menu_Entry_Action_View_Item_Options{}, context_keys: ^platform.Context_Key_Service = nil,
) -> ^Menu_Entry_Action_View_Item {
	item := menu_entry_action_view_item_create(action, services, options, context_keys)
	item.text_only = true
	return item
}

// Replaces the words "enter" and "Escape", whatever their case.
@(private = "file")
symbol_print_enter :: proc(label: string) -> string { // temp
	is_word :: proc(c: u8) -> bool {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_': return true
		}
		return false
	}
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(label); {
		word: string
		if i == 0 || !is_word(label[i - 1]) {
			end := i
			for end < len(label) && is_word(label[end]) do end += 1
			word = label[i:end]
		}
		switch {
		case strings.equal_fold(word, "enter"):
			strings.write_string(&b, "\u23CE")
			i += len(word)
		case strings.equal_fold(word, "escape"):
			strings.write_string(&b, "Esc")
			i += len(word)
		case:
			strings.write_byte(&b, label[i])
			i += 1
		}
	}
	return strings.to_string(b)
}

// #endregion
// #region Submenus

// Looks up the keybinding of an action; `data` is the ^platform.Services.
default_keybinding_provider :: proc(data: rawptr, action: ^base.Action) -> ^base.Resolved_Keybinding {
	return lookup_keybinding((^platform.Services)(data), action.id)
}

// A button that opens a submenu.
Submenu_Entry_Action_View_Item :: struct {
	using dropdown_item: base_ui.Dropdown_Menu_Action_View_Item, // first field
	services:            ^platform.Services,
	theme_listener:      base.Disposable,
}

// `action` must be a Submenu_Item_Action. Of `options`, `class_names` defaults to the icon and `keybinding_provider` to the keybinding
// service. Free with item->destroy().
submenu_entry_action_view_item_create :: proc(
	action: ^base.Action, services: ^platform.Services, options := base_ui.Dropdown_Menu_Action_View_Item_Options{},
) -> ^Submenu_Entry_Action_View_Item {
	m := platform.submenu_item_action_of(action)
	assert(m != nil, "not a submenu of a menu")
	o := options
	if o.class_names == "" do if icon, ok := m.item.icon.(base.Theme_Icon); ok do o.class_names = base.theme_icon_as_class_name(icon, context.temp_allocator)
	if o.keybinding_provider == nil do o.data, o.keybinding_provider = with_services(o, services)

	item := make_new(Submenu_Entry_Action_View_Item)
	item.services = services
	base_ui.dropdown_menu_action_view_item_init(item, action, submenu_provider(action), context_menu_provider(services), o)
	@(static) base_render: proc(item: ^base_ui.Base_Action_View_Item, container: ^dom.Element)
	base_render = item.class.render
	item.class.render = proc(b: ^base_ui.Base_Action_View_Item, container: ^dom.Element) {
		item := (^Submenu_Entry_Action_View_Item)(b)
		base_render(b, container)
		dom.add_class(container, "menu-entry")
		if _, ok := platform.submenu_item_action_of(item.action).item.icon.(platform.Icon_Path); !ok do return
		set_icon_path :: proc(data: rawptr, _: ^platform.Color_Theme) {
			item := (^Submenu_Entry_Action_View_Item)(data)
			icon := platform.submenu_item_action_of(item.action).item.icon.(platform.Icon_Path) or_else {}
			if item.element == nil do return
			clear_menu_entry_icon(item.element)
			set_menu_entry_icon(item.element, themed_icon_uri(item.services, icon), icon.tint)
		}
		set_icon_path(item, nil)
		// refresh when the theme changes in case we go between dark <-> light
		base.dispose(&item.theme_listener)
		item.theme_listener = base.subscribe(&item.services.theme.on_did_color_theme_change, item, set_icon_path)
	}
	item.class.destroy = proc(b: ^base_ui.Base_Action_View_Item) {
		item := (^Submenu_Entry_Action_View_Item)(b)
		base.dispose(&item.theme_listener)
		base_ui.dropdown_menu_action_view_item_deinit(item)
		free_later(item)
	}
	return item
}

@(private = "file")
submenu_provider :: proc(action: ^base.Action) -> base_ui.Action_Provider {
	return {action, proc(data: rawptr) -> []^base.Action {return (^base.Action)(data).actions}}
}

// The callbacks of the options share one `data`. Options that have callbacks of their own must bring a keybinding provider.
@(private = "file")
with_services :: proc(o: base_ui.Dropdown_Menu_Action_View_Item_Options, services: ^platform.Services) -> (rawptr, proc(data: rawptr, action: ^base.Action) -> ^base.Resolved_Keybinding) {
	if o.get_anchor != nil || o.anchor_alignment_provider != nil do return o.data, nil
	return services, default_keybinding_provider
}

Dropdown_With_Default_Action_View_Item_Options :: struct {
	using dropdown:                              base_ui.Dropdown_Menu_Action_View_Item_Options,
	menu_not_as_child:                           bool, // `menuAsChild: false`
	render_keybinding_with_default_action_label: bool,
	toggle_primary_action:                       bool, // the last action that ran becomes the primary one
	primary_action_ids:                          []string, // copied; empty = all may be primary
	exclude_primary_action_from_dropdown:        bool,
}

// A split button: one action of a submenu, with the submenu next to it.
Dropdown_With_Default_Action_View_Item :: struct {
	using base_item:              base_ui.Base_Action_View_Item, // first field
	services:                     ^platform.Services,
	default_options:              Dropdown_With_Default_Action_View_Item_Options,
	default_item:                 ^Menu_Entry_Action_View_Item,
	default_runner:               ^base.Action_Runner, // owned; of a default action that replaced the first one
	dropdown:                     ^base_ui.Dropdown_Menu_Action_View_Item,
	dropdown_runner:              ^base.Action_Runner, // owned; nil when given
	container:                    ^dom.Element,
	primary_container:            ^dom.Element,
	storage_key:                  string, // owned
	filtered:                     [dynamic]^base.Action,
	primary_action_listener:      base.Disposable,
	set_runner:                   proc(item: ^base_ui.Base_Action_View_Item, runner: ^base.Action_Runner),
}

// `action` must be a Submenu_Item_Action. Dropdown visibility: item.dropdown.on_did_change_visibility. Free with item->destroy().
dropdown_with_default_action_view_item_create :: proc(
	action: ^base.Action, services: ^platform.Services, options := Dropdown_With_Default_Action_View_Item_Options{},
) -> ^Dropdown_With_Default_Action_View_Item {
	m := platform.submenu_item_action_of(action)
	assert(m != nil && len(m.actions) > 0, "not a submenu with actions")
	item := make_new(Dropdown_With_Default_Action_View_Item)
	base_ui.base_action_view_item_init(item, nil, action)
	item.services = services
	item.default_options = options
	item.default_options.primary_action_ids = clone_strings(options.primary_action_ids)
	item.filtered.allocator = heap()
	item.storage_key = fmt.aprintf("%s_lastActionId", string(m.item.submenu), allocator = heap())
	o := &item.default_options

	// determine default action
	default_action: ^base.Action
	if o.toggle_primary_action {
		if id, ok := platform.storage_service_get(services.storage, item.storage_key, .Workspace); ok {
			for a in m.actions do if a.id == id && can_be_primary(item, a) {
				default_action = a
				break
			}
		}
	}
	if default_action == nil do for a in m.actions do if can_be_primary(item, a) {
		default_action = a
		break
	}
	if default_action == nil do default_action = m.actions[0]
	item.default_item = create_default_item(item, default_action)

	d := options.dropdown
	if d.keybinding_provider == nil do d.data, d.keybinding_provider = with_services(d, services)
	d.menu_as_child = d.menu_as_child || !options.menu_not_as_child
	if d.class_names == "" do d.class_names = "codicon codicon-chevron-down"
	if d.action_runner == nil {
		item.dropdown_runner = make_new(base.Action_Runner)
		d.action_runner = item.dropdown_runner
	}
	// Resolved when the dropdown opens, so that it omits the current primary action.
	provider := submenu_provider(action)
	if o.exclude_primary_action_from_dropdown do provider = {item, proc(data: rawptr) -> []^base.Action {
		item := (^Dropdown_With_Default_Action_View_Item)(data)
		clear(&item.filtered)
		for a in item.action.actions do if a.id != item.default_item.action.id do append(&item.filtered, a)
		base.separator_clean(&item.filtered)
		return item.filtered[:]
	}}
	item.dropdown = base_ui.dropdown_menu_action_view_item_create(action, provider, context_menu_provider(services), d)
	if o.toggle_primary_action do listen_for_primary_action(item)

	item.class.render = dropdown_with_default_render
	item.class.set_action_context = proc(b: ^base_ui.Base_Action_View_Item, ctx: rawptr) {
		item := (^Dropdown_With_Default_Action_View_Item)(b)
		item.ctx = ctx
		item.default_item->set_action_context(ctx)
		item.dropdown->set_action_context(ctx)
	}
	item.set_runner = item.class.set_action_runner
	item.class.set_action_runner = proc(b: ^base_ui.Base_Action_View_Item, runner: ^base.Action_Runner) {
		item := (^Dropdown_With_Default_Action_View_Item)(b)
		item.set_runner(b, runner)
		item.default_item->set_action_runner(runner)
		// Without an allowlist, retain the private runner so only dropdown executions become primary.
		if !item.default_options.toggle_primary_action || len(item.default_options.primary_action_ids) > 0 do item.dropdown->set_action_runner(runner)
	}
	item.class.focus = proc(b: ^base_ui.Base_Action_View_Item, from_right: bool) {
		item := (^Dropdown_With_Default_Action_View_Item)(b)
		if from_right {
			item.dropdown->focus(false)
		} else if el := item.default_item.element; el != nil {
			set_tab_index(el, 0)
			dom.focus(el)
		}
	}
	item.class.blur = proc(b: ^base_ui.Base_Action_View_Item) {
		item := (^Dropdown_With_Default_Action_View_Item)(b)
		if el := item.default_item.element; el != nil do set_tab_index(el, -1)
		item.dropdown->blur()
		if item.container != nil do dom.blur(item.container)
	}
	item.class.set_focusable = proc(b: ^base_ui.Base_Action_View_Item, focusable: bool) {
		item := (^Dropdown_With_Default_Action_View_Item)(b)
		if el := item.default_item.element; el != nil do set_tab_index(el, 0 if focusable else -1)
		if !focusable do item.dropdown->set_focusable(false)
	}
	item.class.destroy = proc(b: ^base_ui.Base_Action_View_Item) {
		item := (^Dropdown_With_Default_Action_View_Item)(b)
		base.dispose(&item.primary_action_listener)
		item.default_item->destroy()
		item.dropdown->destroy()
		base_ui.base_action_view_item_deinit(item)
		release_runner(&item.default_runner)
		release_runner(&item.dropdown_runner)
		delete(item.filtered)
		drop_strings(item.default_options.primary_action_ids)
		drop(item.storage_key)
		free_later(item)
	}
	return item
}

@(private = "file")
release_runner :: proc(r: ^^base.Action_Runner) {
	runner := r^
	r^ = nil
	if runner == nil do return
	base.action_runner_destroy(runner)
	free_later(runner)
}

@(private = "file")
create_default_item :: proc(item: ^Dropdown_With_Default_Action_View_Item, action: ^base.Action) -> ^Menu_Entry_Action_View_Item {
	keys := ""
	if item.default_options.render_keybinding_with_default_action_label {
		if k := lookup_keybinding(item.services, action.id); k != nil do keys = fmt.tprintf("(%s)", resolved_keybinding_label(k^))
	}
	return menu_entry_action_view_item_create(action, item.services, {keybinding = keys, hover_delegate = item.default_options.hover_delegate})
}

@(private = "file")
can_be_primary :: proc(item: ^Dropdown_With_Default_Action_View_Item, action: ^base.Action) -> bool {
	if platform.menu_item_action_of(action) == nil do return false // the default item can only show these
	ids := item.default_options.primary_action_ids
	if len(ids) == 0 do return true
	for id in ids do if id == action.id do return true
	return false
}

@(private = "file")
listen_for_primary_action :: proc(item: ^Dropdown_With_Default_Action_View_Item) {
	if len(item.default_options.primary_action_ids) > 0 {
		item.primary_action_listener = base.subscribe(&item.services.commands.on_did_execute_command, item, proc(data: rawptr, e: platform.Command_Event) {
			item := (^Dropdown_With_Default_Action_View_Item)(data)
			for a in item.action.actions do if a.id == e.command_id {
				if platform.menu_item_action_of(a) != nil && can_be_primary(item, a) do update_default_action(item, a)
				return
			}
		})
		return
	}
	// Update before the action is awaited: long-running actions can change context and make toolbars dispose this item before
	// on_did_run fires, losing the selection.
	runner := base_ui.base_action_view_item_get_action_runner(item.dropdown)
	item.primary_action_listener = base.subscribe(&runner.on_will_run, item, proc(data: rawptr, e: base.Run_Event) {
		if platform.menu_item_action_of(e.action) != nil do update_default_action((^Dropdown_With_Default_Action_View_Item)(data), e.action)
	})
}

@(private = "file")
update_default_action :: proc(item: ^Dropdown_With_Default_Action_View_Item, last: ^base.Action) {
	if !can_be_primary(item, last) do return
	// The action may come from a submenu inside, or be the alternative of an item; these go away with this menu as well.
	if item.default_options.toggle_primary_action {
		stored, ok := platform.storage_service_get(item.services.storage, item.storage_key, .Workspace)
		if !ok || stored != last.id do platform.storage_service_store(item.services.storage, item.storage_key, last.id, .Workspace, .Machine)
	}
	if item.default_item.action.id == last.id do return

	item.default_item->destroy()
	release_runner(&item.default_runner)
	item.default_item = create_default_item(item, last)
	item.default_runner = make_new(base.Action_Runner)
	item.default_runner.run_action = proc(_: rawptr, action: ^base.Action, _: rawptr) -> ^base.Promise(struct{}) {return base.action_run(action, nil)}
	item.default_item->set_action_runner(item.default_runner)

	if item.container != nil {
		old := item.primary_container
		item.primary_container = dom.prepend_child(item.container, base_ui.emmet(item.container.doc, ".action-container"))
		item.default_item->render(item.primary_container)
		if old != nil do dom.destroy(old)
		update_primary_checked(item)
	}
}

// Shows the toggled state of the primary action across the whole split button.
@(private = "file")
update_primary_checked :: proc(item: ^Dropdown_With_Default_Action_View_Item) {
	if item.container != nil do dom.toggle_class(item.container, "primary-checked", item.default_item.action.checked.? or_else false)
}

@(private = "file")
dropdown_with_default_render :: proc(b: ^base_ui.Base_Action_View_Item, container: ^dom.Element) {
	item := (^Dropdown_With_Default_Action_View_Item)(b)
	context.allocator = heap()
	item.container = container
	base_ui.base_action_view_item_render(item, container)
	dom.add_class(container, "monaco-dropdown-with-default")

	item.primary_container = base_ui.append_emmet(container, ".action-container")
	item.default_item->render(item.primary_container)
	update_primary_checked(item)
	base.store_add(&item.store, dom.add_listener(container, .Key_Down, item, proc(data: rawptr, e: ^dom.Event) {
		item := (^Dropdown_With_Default_Action_View_Item)(data)
		event := base_ui.standard_keyboard_event(e)
		if item.primary_container == nil || !dom.contains(item.primary_container, e.target) || !key_is(&event, .Right_Arrow) do return
		if el := item.default_item.element; el != nil do set_tab_index(el, -1)
		item.dropdown->focus(false)
		dom.stop_propagation(e)
	}))

	dropdown_container := base_ui.append_emmet(container, ".dropdown-action-container")
	item.dropdown->render(dropdown_container)
	base.store_add(&item.store, dom.add_listener(dropdown_container, .Key_Down, item, proc(data: rawptr, e: ^dom.Event) {
		item := (^Dropdown_With_Default_Action_View_Item)(data)
		event := base_ui.standard_keyboard_event(e)
		if !key_is(&event, .Left_Arrow) do return
		if el := item.default_item.element; el != nil do set_tab_index(el, 0)
		item.dropdown->set_focusable(false)
		if el := item.default_item.element; el != nil do dom.focus(el)
		dom.stop_propagation(e)
	}))
}

// A submenu shown as a select box.
@(private = "file")
submenu_entry_select_action_view_item_create :: proc(action: ^base.Action, doc: ^dom.Document, services: ^platform.Services) -> ^base_ui.Select_Action_View_Item {
	options := make([]base_ui.Select_Option_Item, len(action.actions), context.temp_allocator)
	selected := 0
	found := false
	for a, i in action.actions {
		if a.id == base.SEPARATOR_ID do options[i] = base_ui.SEPARATOR_SELECT_OPTION
		else do options[i] = {text = a.label, is_disabled = !a.enabled}
		if !found && (a.checked.? or_else false) do selected, found = i, true
	}
	label := action.tooltip if action.tooltip != "" else action.label
	item := base_ui.select_action_view_item_create(doc, nil, action, options, selected, context_view_provider(services), DEFAULT_SELECT_BOX_STYLES, {
		aria_label          = label,
		options_as_children = true,
		use_custom_drawn    = !platform.has_native_context_menu(services.configuration),
	})
	@(static) base_render: proc(item: ^base_ui.Base_Action_View_Item, container: ^dom.Element)
	base_render = item.class.render
	item.class.render = proc(b: ^base_ui.Base_Action_View_Item, container: ^dom.Element) {
		base_render(b, container)
		dom.style_set(container, .Border_Color, "var(--vscode-dropdown-border)")
	}
	item.run_action = proc(item: ^base_ui.Select_Action_View_Item, _: string, index: int) {
		if index >= 0 && index < len(item.action.actions) {
			base.action_runner_run(base_ui.base_action_view_item_get_action_runner(item), item.action.actions[index])
		}
	}
	return item
}

// #endregion

Create_Action_View_Item_Options :: struct {
	using dropdown: base_ui.Dropdown_Menu_Action_View_Item_Options, // for submenus; `item` also for menu entries
	context_keys:   ^platform.Context_Key_Service, // for keybindings; default: the root
}

// Creates the item for an action of a menu or for a submenu; nil for other actions, which the action bar then handles itself.
create_action_view_item :: proc(
	action: ^base.Action, doc: ^dom.Document, services: ^platform.Services, options := Create_Action_View_Item_Options{},
) -> ^base_ui.Base_Action_View_Item {
	if platform.menu_item_action_of(action) != nil {
		return menu_entry_action_view_item_create(action, services, {
			draggable = options.draggable,
			keybinding = options.keybinding,
			hover_delegate = options.hover_delegate,
			keybinding_not_rendered_with_label = options.keybinding_not_rendered_with_label,
		}, options.context_keys)
	}
	submenu := platform.submenu_item_action_of(action)
	if submenu == nil do return nil
	if submenu.item.is_selection do return submenu_entry_select_action_view_item_create(action, doc, services)
	if split := submenu.item.is_split_button; split.enabled && len(submenu.actions) > 0 {
		return dropdown_with_default_action_view_item_create(action, services, {
			dropdown = options.dropdown,
			toggle_primary_action = split.toggle_primary_action,
			primary_action_ids = split.primary_action_ids,
			exclude_primary_action_from_dropdown = split.exclude_primary_action_from_dropdown,
		})
	}
	return submenu_entry_action_view_item_create(action, services, options.dropdown)
}

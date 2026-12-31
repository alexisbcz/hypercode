// The registries that feature packages fill at startup, before the first window opens. Everything stays registered until the
// application ends; the strings of all descriptors must live as long (constants do).
package workbench

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"

@(private = "file")
Command_Registration :: struct {
	desc: Command_Descriptor,
}

@(private)
Registry :: struct {
	features:           [dynamic]^Feature,
	containers:         [dynamic]^View_Container_Descriptor,
	views:              [dynamic]^View_Descriptor,
	welcome:            [dynamic]View_Welcome_Content,
	pane_descriptors:   [dynamic]^Editor_Pane_Descriptor,
	openers:            [dynamic]^Editor_Opener,
	serializers:        [dynamic]^Editor_Serializer,
	close_participants: [dynamic]Close_Participant_Factory,
	editor_area:        Editor_Area_Factory,
	commands:           [dynamic]^Command_Registration,
	store:              base.Disposable_Store,
	ready:              bool,
}

// For participants that exist once per window: they get the window with the call.
Close_Participant_Factory :: struct {
	id:           string,
	before_close: proc(w: ^Workbench, reason: Close_Reason) -> ^base.Promise(bool),
	will_close:   proc(w: ^Workbench, reason: Close_Reason) -> ^base.Promise(struct{}),
}

@(private)
the_registry: Registry

@(private)
registry :: proc() -> ^Registry {
	r := &the_registry
	if !r.ready {
		r.ready = true
		h := sh_heap()
		r.features.allocator, r.containers.allocator, r.views.allocator, r.welcome.allocator = h, h, h, h
		r.pane_descriptors.allocator, r.openers.allocator, r.serializers.allocator, r.close_participants.allocator = h, h, h, h
		r.commands.allocator, r.store.items.allocator = h, h
	}
	return r
}

@(private)
registry_shutdown :: proc() {
	r := registry()
	base.store_destroy(&r.store)
	sh_intern_shutdown()
	for x in r.features do free(x, sh_heap())
	for x in r.containers do free(x, sh_heap())
	for x in r.views do free(x, sh_heap())
	for x in r.pane_descriptors {
		delete(x.input_types, sh_heap())
		free(x, sh_heap())
	}
	for x in r.openers do free(x, sh_heap())
	for x in r.serializers do free(x, sh_heap())
	for x in r.commands do free(x, sh_heap())
	delete(r.features)
	delete(r.containers)
	delete(r.views)
	delete(r.welcome)
	delete(r.pane_descriptors)
	delete(r.openers)
	delete(r.serializers)
	delete(r.close_participants)
	delete(r.commands)
	r^ = {}
}

// For registrations of lower layers (platform.register_action2 and the like): disposed at the very end.
register_disposable :: proc(d: base.Disposable) {base.store_add(&registry().store, d)}

register_feature :: proc(feature: Feature) {
	append(&registry().features, new_clone(feature, sh_heap()))
}

// The instance that `create` of the feature returned in this window; nil before that.
feature_instance :: proc(w: ^Workbench, id: string) -> rawptr {
	for f in w.features do if f.feature.id == id do return f.instance
	return nil
}

@(private)
features_start :: proc(w: ^Workbench, phase: Lifecycle_Phase) {
	for feature in registry().features do if feature.phase == phase && feature.create != nil {
		instance := feature.create(feature.data, w)
		append(&w.features, Feature_Instance{feature, instance})
	}
}

@(private)
features_stop :: proc(w: ^Workbench) {
	for len(w.features) > 0 {
		f := pop(&w.features)
		if f.feature.destroy != nil do f.feature.destroy(f.instance)
	}
	delete(w.features)
	w.features = {}
}

// ---------------------------------------------------------------------------------------------------------------------
// Views

// Containers show in their location with one icon or tab each. Registering one also registers the command that opens it.
register_view_container :: proc(desc: View_Container_Descriptor) {
	r := registry()
	for c in r.containers do assert(c.id != desc.id, "Two view containers with the same id")
	c := new_clone(desc, sh_heap())
	append(&r.containers, c)
	open := c.open_command.? or_else View_Open_Command{}
	groups := [View_Container_Location]string{.Side_Bar = "3_views", .Panel = "4_panels", .Auxiliary_Bar = "3_views"}
	menus := [?]platform.Action2_Menu{{id = platform.MENU_MENUBAR_VIEW_MENU, group = groups[c.location], order = c.order}}
	keys := [?]platform.Keybinding_Rule{{keys = open.keybinding, weight = int(platform.Keybinding_Weight.Workbench_Contrib)}}
	register_command({
		id             = open.id if open.id != "" else c.id,
		title          = open.title if open.title != "" else c.title,
		mnemonic_title = open.mnemonic_title,
		category       = "View",
		palette        = true,
		menus          = menus[:],
		keybindings    = keys[:] if has_keys(open.keybinding) else nil,
		data           = c,
		run            = proc(data: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
			views_toggle_container(w, (^View_Container_Descriptor)(data).id)
			return nil
		},
	})
}

// A collapsible pane in a container. Registers the command "<id>.focus" and, with `focus_command`, that one too.
register_view :: proc(desc: View_Descriptor) {
	r := registry()
	for v in r.views do assert(v.id != desc.id, "Two views with the same id")
	v := new_clone(desc, sh_heap())
	if v.weight == 0 do v.weight = 20
	append(&r.views, v)
	run :: proc(data: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
		views_open_view(w, (^View_Descriptor)(data).id, true)
		return nil
	}
	id := sh_intern(strings.concatenate({v.id, ".focus"}, context.temp_allocator))
	title := sh_intern(strings.concatenate({"Focus on ", v.name, " View"}, context.temp_allocator))
	open, has_open := v.focus_command.?
	if !has_open || open.id != id do register_command({id = id, title = title, category = "View", palette = !has_open, precondition = v.when_, data = v, run = run})
	if has_open {
		keys := [?]platform.Keybinding_Rule{{keys = open.keybinding, weight = int(platform.Keybinding_Weight.Workbench_Contrib)}}
		register_command({
			id = open.id, title = open.title if open.title != "" else v.name, mnemonic_title = open.mnemonic_title, category = "View", palette = true,
			precondition = v.when_, keybindings = keys[:] if has_keys(open.keybinding) else nil, data = v, run = run,
		})
	}
}

@(private = "file")
has_keys :: proc(k: platform.Keybindings) -> bool {
	return k.primary != 0 || len(k.secondary) > 0 || k.mac != nil || k.win != nil || k.linux != nil
}

register_view_welcome_content :: proc(content: View_Welcome_Content) {
	append(&registry().welcome, content)
}

// Borrowed until the next registration.
get_view_container_descriptors :: proc() -> []^View_Container_Descriptor {return registry().containers[:]}
get_view_descriptors :: proc() -> []^View_Descriptor {return registry().views[:]}

// ---------------------------------------------------------------------------------------------------------------------
// Commands

register_command :: proc(desc: Command_Descriptor) {
	r := registry()
	c := new_clone(Command_Registration{desc}, sh_heap())
	append(&r.commands, c)
	// Slices are only needed now: platform copies the items.
	c.desc.menus, c.desc.keybindings = nil, nil
	rules := make([]platform.Keybinding_Rule, len(desc.keybindings), context.temp_allocator)
	copy(rules, desc.keybindings)
	for &rule in rules do if rule.weight == 0 do rule.weight = int(platform.Keybinding_Weight.Workbench_Contrib)
	icon: platform.Icon
	if desc.icon.id != "" do icon = desc.icon
	base.store_add(&r.store, platform.register_action2({
		command = {
			id           = desc.id,
			title        = platform.command_title(desc.title, desc.mnemonic_title),
			category     = {value = desc.category},
			icon         = icon,
			precondition = desc.precondition,
			toggled      = {condition = desc.toggled},
			metadata     = desc.metadata,
		},
		f1         = desc.palette,
		menu       = desc.menus,
		keybinding = rules,
		data       = c,
		run        = run_command,
	}))
}

@(private = "file")
run_command :: proc(data: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
	c := (^Command_Registration)(data)
	w := workbench_of(services)
	if w == nil do return nil
	if c.desc.requires_trust && !workspace_is_trusted(w) do return run_after_trust(c, w, args)
	return c.desc.run(c.desc.data, w, args)
}

// Runs the command once the user trusts the folder. Arguments that are not plain values do not survive the question, so such a
// command only asks.
@(private = "file")
run_after_trust :: proc(c: ^Command_Registration, w: ^Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
	Pending :: struct {
		command: ^Command_Registration,
		window:  int,
		values:  []base.Js_Value,
		lost:    bool,
	}
	p := sh_new(Pending)
	p.command, p.window = c, w.id
	p.values = make([]base.Js_Value, len(args), sh_heap())
	for arg, i in args {
		switch v in arg {
		case base.Js_Value: p.values[i] = base.js_value_clone(v, sh_heap())
		case string: p.values[i] = base.js_string(v, sh_heap())
		case bool: p.values[i] = v
		case f64: p.values[i] = v
		case int: p.values[i] = f64(v)
		case: p.lost = true
		}
	}
	asked := workspace_request_trust(w, "This command runs programs from the folder.")
	defer base.promise_release(asked)
	_ = sh_then(asked, p, proc(data: rawptr, trusted: bool, err: base.Error) {
		p := (^Pending)(data)
		w := application_get_window(p.window)
		if err == nil && trusted && w != nil && !p.lost {
			list := make([]any, len(p.values), context.temp_allocator)
			for &v, i in p.values do list[i] = v
			platform.command_service_run(w.services.commands, p.command.desc.id, ..list)
		}
	}, proc(data: rawptr) {
		p := (^Pending)(data)
		for v in p.values do base.js_value_destroy(v, sh_heap())
		delete(p.values, sh_heap())
		free(p, sh_heap())
	})
	return nil
}

// Runs a command in a window; failures become notifications.
run_command_by_id :: proc(w: ^Workbench, id: string, args: ..any) {
	platform.command_service_run(w.services.commands, id, ..args)
}

// A menu of the native menu bar or a submenu inside of another menu.
register_submenu :: proc(parent, submenu: platform.Menu_Id, title: string, group := "", order: f64 = 0, mnemonic_title := "", when_: ^platform.Context_Key_Expression = nil) {
	register_disposable(platform.menu_registry_append_menu_item(parent, platform.Submenu_Item{
		title = platform.command_title(title, mnemonic_title), submenu = submenu, group = group, order = order, when_ = when_,
	}))
}

// An existing command in one more menu.
register_menu_item :: proc(menu: platform.Menu_Id, command_id, title: string, group := "", order: f64 = 0, when_: ^platform.Context_Key_Expression = nil, mnemonic_title := "") {
	register_disposable(platform.menu_registry_append_menu_item(menu, platform.Menu_Item{
		command = {id = command_id, title = platform.command_title(title, mnemonic_title)}, group = group, order = order, when_ = when_,
	}))
}

// ---------------------------------------------------------------------------------------------------------------------
// Settings

// A section of settings, before the first window opens. The slices inside the schemas must live until shutdown.
register_settings :: proc(id, title: string, order: int, settings: []Setting) {
	node := platform.configuration_node_create(id, title, order)
	for s in settings do platform.configuration_node_add_property(node, s.key, s.schema)
	_ = platform.configuration_registry_register_configuration(platform.get_configuration_registry(), node)
}

// ---------------------------------------------------------------------------------------------------------------------
// Editors

// The implementation of the editor groups. Exactly one; without it the editor area stays empty.
register_editor_area :: proc(factory: Editor_Area_Factory) {registry().editor_area = factory}

register_editor_pane :: proc(desc: Editor_Pane_Descriptor) {
	d := new_clone(desc, sh_heap())
	d.input_types = slice.clone(desc.input_types, sh_heap())
	append(&registry().pane_descriptors, d)
}

register_editor_opener :: proc(opener: Editor_Opener) {
	append(&registry().openers, new_clone(opener, sh_heap()))
}

register_editor_serializer :: proc(serializer: Editor_Serializer) {
	append(&registry().serializers, new_clone(serializer, sh_heap()))
}

// The pane that shows inputs of this type; the latest registration wins. nil = none.
get_editor_pane_descriptor :: proc(input_type_id: string) -> ^Editor_Pane_Descriptor {
	#reverse for d in registry().pane_descriptors do if slice.contains(d.input_types, input_type_id) do return d
	return nil
}
get_editor_pane_descriptors :: proc() -> []^Editor_Pane_Descriptor {return registry().pane_descriptors[:]}
get_editor_openers :: proc() -> []^Editor_Opener {return registry().openers[:]}
get_editor_serializer :: proc(input_type_id: string) -> ^Editor_Serializer {
	#reverse for s in registry().serializers do if s.type_id == input_type_id do return s
	return nil
}

// Call it first in the constructor of an input. The new input has one reference, for the caller.
editor_input_init :: proc(input: ^Editor_Input, type_id: string, procs: ^Editor_Input_Procs, capabilities := Editor_Input_Capabilities{}) {
	input.type_id, input.procs, input.capabilities, input.refs = type_id, procs, capabilities, 1
}

editor_input_retain :: proc(input: ^Editor_Input) -> ^Editor_Input {
	input.refs += 1
	return input
}

// The last reference fires on_will_dispose and destroys the input.
editor_input_release :: proc(input: ^Editor_Input) {
	if input == nil do return
	input.refs -= 1
	if input.refs > 0 || input.disposed do return
	input.disposed = true
	base.fire(&input.on_will_dispose, struct{}{})
	base.emitter_destroy(&input.on_did_change_label)
	base.emitter_destroy(&input.on_did_change_dirty)
	base.emitter_destroy(&input.on_did_change_capabilities)
	base.emitter_destroy(&input.on_will_dispose)
	input.procs.destroy(input)
}

editor_input_is_dirty :: proc(input: ^Editor_Input) -> bool {return input.is_dirty != nil && input.is_dirty(input)}

editor_input_matches :: proc(a, b: ^Editor_Input) -> bool {
	if a == b do return true
	if a == nil || b == nil do return false
	if a.matches != nil do return a.matches(a, b)
	if a.type_id != b.type_id || a.editor_id != b.editor_id do return false
	x, has_x := a.resource.?
	y, has_y := b.resource.?
	return has_x && has_y && base.ext_uri_is_equal(base.EXT_URI_BIASED_IGNORE_PATH_CASE, x, y)
}

// ---------------------------------------------------------------------------------------------------------------------
// Closing

// For a participant of every window. For one object use add_close_participant.
register_close_participant :: proc(participant: Close_Participant_Factory) {
	append(&registry().close_participants, participant)
}

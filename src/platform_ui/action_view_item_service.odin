// Ported from vscode/src/vs/platform/actions/browser/actionViewItemService.ts (MIT)
package platform_ui

import "core:fmt"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// Makes the item of an action in a toolbar, or returns nil for the default one.
Action_View_Item_Factory :: struct {
	data:   rawptr,
	create: proc(data: rawptr, action: ^base.Action, options: base_ui.Action_View_Item_Options, services: ^platform.Services, doc: ^dom.Document) -> ^base_ui.Base_Action_View_Item,
}

// Lets others replace the items of menus. Found with platform.services_get(services, Action_View_Item_Service).
Action_View_Item_Service :: struct {
	services:      ^platform.Services,
	providers:     map[string]Action_View_Item_Factory, // by "menu/command", keys owned
	on_did_change: base.Emitter(platform.Menu_Id),
}

// Registers itself with the services.
action_view_item_service_create :: proc(services: ^platform.Services) -> ^Action_View_Item_Service {
	s := make_new(Action_View_Item_Service)
	s.services = services
	s.providers = make(map[string]Action_View_Item_Factory, heap())
	platform.services_set(services, s)
	return s
}

// Dispose the registrations first.
action_view_item_service_destroy :: proc(s: ^Action_View_Item_Service) {
	if platform.services_get(s.services, Action_View_Item_Service) == s do platform.services_set(s.services, (^Action_View_Item_Service)(nil))
	for key in s.providers do drop(key)
	delete(s.providers)
	base.emitter_destroy(&s.on_did_change)
	free_later(s)
}

// `id` is that of a command or of a submenu. When the items of the provider change, call action_view_item_service_changed.
action_view_item_service_register :: proc(s: ^Action_View_Item_Service, menu: platform.Menu_Id, id: string, factory: Action_View_Item_Factory) -> base.Disposable {
	Registration :: struct {
		service: ^Action_View_Item_Service,
		key:     string,
	}
	key := make_key(menu, id)
	assert(key not_in s.providers, "a provider for this command and menu is already registered")
	r := make_new(Registration)
	r^ = {s, clone(key)}
	s.providers[r.key] = factory
	return base.to_disposable(r, proc(data: rawptr) {
		r := (^Registration)(data)
		delete_key(&r.service.providers, r.key)
		drop(r.key)
		free_later(r)
	})
}

// Makes the toolbars of a menu ask their providers again.
action_view_item_service_changed :: proc(s: ^Action_View_Item_Service, menu: platform.Menu_Id) {
	base.fire(&s.on_did_change, menu)
}

action_view_item_service_look_up :: proc(s: ^Action_View_Item_Service, menu: platform.Menu_Id, id: string) -> (Action_View_Item_Factory, bool) {
	return s.providers[make_key(menu, id)]
}

@(private = "file")
make_key :: proc(menu: platform.Menu_Id, id: string) -> string {return fmt.tprintf("%s/%s", string(menu), id)}

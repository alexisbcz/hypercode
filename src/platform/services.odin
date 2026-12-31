// Written for Hypercode in place of upstream's dependency injection (vs/platform/instantiation is not ported).
// One struct collects every service and is passed explicitly. See services_create for the order.
package platform

import "base:runtime"
import "core:fmt"
import "hc:base"

// Every service of this package allocates its internal state here, so that callbacks may run under any context.
@(private)
heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

// The concrete services are created by services_create. The interfaces below them are implemented by higher layers, which set
// the pointer before anything can call them and keep ownership. Services read this struct at the time of use.
Services :: struct {
	disk:             ^Disk_File_System_Provider,
	commands:         ^Command_Service,
	context_keys:     ^Context_Key_Service, // the root; views use scoped children
	configuration:    ^Configuration_Service,
	files:            ^File_Service,
	uri_identity:     ^Uri_Identity_Service,
	undo_redo:        ^Undo_Redo_Service,
	markers:          ^Marker_Service,
	storage:          ^Storage_Service,
	menus:            ^Menu_Service,
	opener:           ^Opener_Service,
	labels:           ^Label_Service,
	theme:            ^Theme_Service,
	clipboard:        ^Clipboard_Service,
	keybindings:      ^Keybinding_Service,

	notification:     ^Notification_Service,
	dialog:           ^Dialog_Service,
	file_dialog:      ^File_Dialog_Service,
	progress:         ^Progress_Service,
	editor_progress:  ^Progress_Indicator,
	layout:           ^Layout_Service,
	accessibility:    ^Accessibility_Service,
	workspace:        ^Workspace_Context_Service,
	workspace_trust:  ^Workspace_Trust_Management_Service,
	trust_enablement: ^Workspace_Trust_Enablement_Service,
	trust_requests:   ^Workspace_Trust_Request_Service,

	// Services of the editor and application layers, one per type.
	others:           map[typeid]rawptr,
}

// Replaces upstream's accessor.get(IFoo) for services that this package does not know. nil when absent.
services_get :: proc(s: ^Services, $T: typeid) -> ^T {
	return cast(^T)s.others[T]
}

// The service stays owned by the caller. nil removes it.
services_set :: proc(s: ^Services, service: ^$T) {
	if s.others.allocator.procedure == nil do s.others.allocator = heap()
	if service == nil do delete_key(&s.others, typeid_of(T))
	else do s.others[T] = service
}

Services_Options :: struct {
	user_settings:            base.Uri, // settings.json; without a scheme the settings live in memory
	user_keybindings:         base.Uri, // keybindings.json; without a scheme there are only the defaults
	storage_file:             string, // where UI state persists; "" keeps it in memory
	user_home:                string, // the path to show as "~"; "" for none
	untitled_workspaces_home: base.Uri, // the folder of workspace files without a name
	layout_defaults:          ^Configuration_Model, // optional, borrowed: see configuration_service_update_layout_configuration
}

// Everything that upstream registers when its modules load. Call once at startup, before services_create and before the
// registrations of higher layers.
register_platform :: proc() {
	register_common_context_keys()
	register_common_commands()
	register_context_key_commands()
	register_default_colors()
	register_default_icons()
	register_keyboard_configuration()
	register_menu_actions()
	register_history_navigation()
}

// Creates the concrete services, each after those it uses. Register the settings, commands and keybindings of higher layers first:
// they are read here. The settings files load in the background, so wait for configuration_service_initialize before showing UI that
// depends on them. Owned by the caller; the struct must not be copied.
services_create :: proc(options: Services_Options) -> ^Services {
	s := new(Services, heap())
	s.others.allocator = heap()

	// Nothing above the file system
	s.files = file_service_create()
	s.disk = disk_file_system_provider_create()
	_ = file_service_register_provider(s.files, base.SCHEMAS_FILE, &s.disk.provider)
	s.uri_identity = uri_identity_service_create(s.files)
	s.storage = storage_service_create(options.storage_file)
	s.configuration = configuration_service_create(s.files, options.user_settings)
	if options.layout_defaults != nil do configuration_service_update_layout_configuration(s.configuration, options.layout_defaults)

	// Independent state
	s.theme = theme_service_create()
	s.markers = marker_service_create()
	s.clipboard = clipboard_service_create()
	s.undo_redo = undo_redo_service_create(s)

	// Commands and what leads to them
	s.context_keys = context_key_service_create(s.configuration)
	s.commands = command_service_create(s)
	s.keybindings = keybinding_service_create(s, options.user_keybindings)
	s.menus = menu_service_create(s)
	s.opener = opener_service_create(s)
	s.labels = label_service_create(s, options.user_home, options.untitled_workspaces_home)
	return s
}

// In the reverse order. Higher layers destroy their services, views, menus and scoped context key services first, and dispose what
// they registered with a service. Saves the storage.
services_destroy :: proc(s: ^Services) {
	if err := storage_service_save_now(s.storage); err != nil do fmt.eprintln("Cannot save the UI state:", base.get_error_message(err))
	label_service_destroy(s.labels)
	opener_service_destroy(s.opener)
	menu_service_destroy(s.menus)
	keybinding_service_destroy(s.keybindings)
	command_service_destroy(s.commands)
	context_key_service_destroy(s.context_keys)
	undo_redo_service_destroy(s.undo_redo)
	clipboard_service_destroy(s.clipboard)
	marker_service_destroy(s.markers)
	theme_service_destroy(s.theme)
	configuration_service_destroy(s.configuration)
	storage_service_destroy(s.storage)
	uri_identity_service_destroy(s.uri_identity)
	file_service_destroy(s.files)
	disk_file_system_provider_destroy(s.disk)
	delete(s.others)
	free(s, heap())
}

// Frees the registries. Last of all, after services_destroy; no registration may be disposed afterwards.
platform_shutdown :: proc() {
	history_shutdown()
	dnd_shutdown()
	menu_registry_shutdown()
	keybindings_registry_shutdown()
	commands_registry_shutdown()
	theming_registry_shutdown()
	icon_registry_shutdown()
	color_registry_shutdown()
	configuration_registry_shutdown()
	json_contribution_registry_shutdown()
	local_selection_transfer_clear()
	// Interned names and context key expressions, which all the others borrow
	contextkey_shutdown()
}

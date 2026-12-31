// Ported from vscode/src/vs/editor/common/viewModel/viewContext.ts (MIT)
package editor_common

import "hc:platform"

// Everything but the theme is borrowed.
View_Context :: struct {
	configuration: ^Editor_Configuration,
	view_model:    ^View_Model,
	view_layout:   ^View_Layout,
	theme:         Editor_Theme,
}

view_context_create :: proc(configuration: ^Editor_Configuration, theme: ^platform.Color_Theme, model: ^View_Model) -> View_Context {
	return {configuration = configuration, view_model = model, view_layout = model.view_layout, theme = editor_theme_create(theme)}
}

view_context_add_event_handler :: proc(c: ^View_Context, event_handler: ^View_Event_Handler) {
	view_model_add_view_event_handler(c.view_model, event_handler)
}

view_context_remove_event_handler :: proc(c: ^View_Context, event_handler: ^View_Event_Handler) {
	view_model_remove_view_event_handler(c.view_model, event_handler)
}

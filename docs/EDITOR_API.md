# Code editor API for contributions

Package `src/editor_browser` (`ec` = `hc:editor_common`). It runs in the app. Layer: `editor_contrib` sits above it.

- **Registration** is explicit, from one `register_*` procedure per feature, never `@(init)`, before the first editor is created:
  `register_editor_contribution(id, create(editor) -> ec.Editor_Contribution, instantiation)`, `register_editor_action`,
  `register_multi_editor_action`, `register_editor_command`, `register_editor_action2`, `register_model_and_position_command`,
  `register_multi_command` (editor_extensions.odin).
- **Runners**: `proc(data, services, editor, args: base.Js_Value) -> ^base.Promise(struct{})`; nil means done. Ids, strings and metadata
  must live until `editor_extensions_shutdown`; option slices only for the call.
- **Contributions** are allocated in `create` and freed in `dispose`. Only `.Eager` ones may save and restore view state.
  `code_editor_get_contribution(editor, id)` returns the contribution's `data` pointer.
- **Editor**: every ICodeEditor method is `code_editor_<name>(editor, ...)`. Options are fields of `code_editor_get_options(editor)`; never
  keep that pointer. `editor.services` holds the services, `editor.context_key_service` the scoped keys.
- **Events**: `base.subscribe(&editor.on_did_x, data, cb)`. Focus events come from `code_editor_on_did_focus_editor_text(editor)` and its
  `_blur_editor_text`, `_focus_editor_widget`, `_blur_editor_widget` siblings.
- **Decorations**: `Editor_Decorations_Collection{editor = e}` with `_set/_clear/_append/_get_range`, then
  `code_editor_decorations_collection_destroy`, which leaves the decorations in the model (clear first).
- **Drops**: set `event.is_handled^ = true` in `on_drop_into_editor` to take one.
- Never destroy a text model inside an event of an editor that shows it (asserts); postpone it.
- `Code_Editor_Service`, `ec.Model_Service` and `ec.Language_Features_Service` must exist before the first editor.

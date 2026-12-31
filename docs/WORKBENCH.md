# Workbench: how feature packages plug in

`src/workbench` is the shell: windows, layout, views, commands, menus, editor groups, text files. A feature package `wb_*` imports it,
never the other way round. Read `workbench.odin` (all types) and `register.odin` (all registration procedures) first: they are the API.
Behaviour reference: `upstream/vscode/src/vs/workbench`.

## A feature package

One public procedure, called once by `app` through `Application_Options.register`, before settings are read and windows exist:

```odin
register_search :: proc() {
	wb.register_settings("search", "Search", 13, {wb.setting_bool("search.smartCase", "Search case-sensitively if ...", false)})
	wb.register_view_container({id = "workbench.view.search", title = "Search", icon = base.CODICON_SEARCH, order = 1, location = .Side_Bar,
		merge_single_view = true, open_command = wb.View_Open_Command{keybinding = {primary = base.KEY_MOD_CTRL_CMD | base.KEY_MOD_SHIFT | u32(base.Key_Code.Key_F)}}})
	wb.register_view({id = "workbench.view.search", container_id = "workbench.view.search", name = "Search", create = create_view})
	wb.register_command({id = "search.action.clear", title = "Clear Search Results", category = "Search", palette = true, run = clear})
	wb.register_feature({id = "search", phase = .Ready, create = create, destroy = destroy})
}
```

- Descriptor strings, enum lists and schemas must live until shutdown: constants or file-level variables. The slices `menus` and
  `keybindings` are copied. Never put an array of a local variable into a `Setting`.
- Registrations of lower layers (`platform.register_action2`, `ec` providers, quick access) return a Disposable: give it to
  `register_disposable`, or to `w.store` when it belongs to one window.
- **Features** (`register_feature`): one instance per window. `create(data, w)` returns it, `feature_instance(w, id)` finds it.
  `destroy` runs in reverse order while all services still exist. Phases: `.Starting` (services only: `w.editors`, `w.views` are not
  there), `.Ready` (parts exist), `.Restored` (views and editors are back), `.Eventually` (2.5 s later; slow things).
- No global state per window: hang it on the feature instance or the view.
- Asynchronous callbacks: keep `w.id`, not `w`, and look it up with `application_get_window(id)`; nil = the window is gone.

## The window

`Workbench` is one window. In a command handler you get it as `w`; elsewhere `workbench_of(services)`.

- `w.services`: `platform.Services` of this window. `files`, `disk`, `uri_identity`, `theme` and `clipboard` are shared by all windows,
  the rest is per window. Interfaces: `notification`, `dialog`, `file_dialog`, `progress`, `workspace`, ... are all set.
- `w.editor_services`, `w.ui`: services of the editor and widget layers; also through `platform.services_get(w.services, T)`.
- `w.workspace.folders`: the open folders; none in an empty window. `w.workspace_info.service` has the change events.
  `workbench_state(w)`, `workspace_label(w)`, `workspace_update_setting(w, key, value, folder)` (writes `.vscode/settings.json`).
- `setting_update(w, key, value, target)` writes a setting (default: that of the user) and reports failures.
- `application()` has what windows share: `paths`, `recents`, `themes`. `application_theme()` is the current `^theming.Theme`;
  `application().themes.on_did_change` fires after everything has the new colours.
- Opening another folder makes a new `Workbench` in the place of the old one. Only the folders of an open workspace can change while a window
  lives: listen to `w.workspace_info.service.on_did_change_workspace_folders`.

## Workspaces with several folders (`workspace_edit.odin`)

A window is empty, has one folder, or has a workspace: a `.code-workspace` file, or an untitled one in
`<user data>/untitled-workspaces/<id>/workspace.json`. Untitled ones come back at every start until they are saved or discarded; closing their
window asks (`window.confirmSaveUntitledWorkspace`). All of these return `^base.Promise(bool)`: false = the user cancelled, a close
participant objected, or it failed. Failures are reported already, so release the promise if you do not need the answer.

- `workspace_add_folders(w, paths, index := -1)`: absolute paths of folders (check that they are folders), `index` = place among
  `w.workspace.folders`. For drops on the explorer. Folders that are there already are skipped.
- `workspace_pick_and_add_folders(w)`: the same with a dialog. For the context menu.
- `workspace_remove_folders(w, paths)`: the files stay on the disk. The only folder of a window without a workspace closes.
- `workspace_save_as(w)`, `workspace_is_untitled(w)`, `application_close_folder(w)` (also closes a workspace).
- Commands: `workbench.action.addRootFolder`, `workbench.action.removeRootFolder` (argument: a path; without one it asks),
  `workbench.action.saveWorkspaceAs`, `workbench.action.openWorkspace`, `workbench.action.closeFolder`. Do not register these ids again; put them into
  menus with `platform.menu_registry_append_menu_item`.

An open workspace changes in place, without a restart. A window with one folder or none becomes a **new** `Workbench` with an untitled workspace
(and Save As makes a new one too): participants are asked first, then the workspace storage (layout, open editors, everything in scope
`.Workspace`) and the backups move along. So look `w` up again after these promises.

Trust: a trusted window asks before it takes a folder that is not trusted. "No" adds it and puts the whole window into Restricted Mode.

## Views

A container is an icon in the activity bar or a tab in the panel (`location`; the user can move it). A view is a collapsible pane in it.

- `register_view_container` also registers the command that opens it (id = that of the container unless `open_command` has one), with a menu
  item in View. `register_view` registers `<view id>.focus`.
- `create(data, w, view)` fills `view.body` when the view first shows, never before the features of phase `.Ready` exist,
  and returns the `View_Content` callbacks (`destroy` runs before the features end). Use `view.context_keys` for
  lists and toolbars inside.
- Title actions: menu items on `platform.MENU_VIEW_TITLE` with `when_ = context_key_expr_equals("view", id)`, group `navigation` for icons,
  others go to "...". For a container: `MENU_VIEW_CONTAINER_TITLE` with the key `viewContainer`.
- Empty state: `register_view_welcome_content` and `view_set_empty(view, true)`. A line that is only a link becomes a button.
- Tools: `view_set_badge`, `view_set_title/description/message`, `view_progress_begin/end`, `views_open_view(w, id, focus)`,
  `views_is_view_visible`, `view.on_did_change_visibility`. Do no work while `set_visible(false)`.

## Commands, menus, keybindings

`register_command` = command + palette entry + menu items + keybindings. `run` returns nil or a promise reference; a rejection becomes a
notification. Run others with `run_command_by_id(w, id, args...)`. An id registered twice is a bug: the shell has the ids in
`shell_commands.odin`, the editor area those in `editor_*.odin`.

- Menus: `platform.MENU_*`. The native menu bar is built from `MENU_MENUBAR_*`: File, Edit, Selection, View, Go, Run (`DEBUG`), Terminal, Help
  exist and stay hidden while empty; settings items go to `MENU_MENUBAR_PREFERENCES_MENU` (application menu) and `MENU_GLOBAL_ACTIVITY`
  (gear). Groups sort by name; `mnemonic_title` may contain `&&`.
- Context menus: `popup_menu_show(w, {menu, anchor, context_keys, args})`. Native by default.
- Context keys of the shell: `workbenchState` (empty/folder/workspace), `workspaceFolderCount`, `isWorkspaceTrusted`, `focusedView`, `activeViewlet`,
  `activePanel`, `view.<id>.visible`, `sideBarVisible`, `sideBarFocus`, `panelVisible`, `panelFocus`, `panelPosition`, `inZenMode`, `config.<setting>`.
- **Quick access**: `platform_ui.quick_access_register_provider`, shown with `quick_access_open(w, prefix)`. The shell has `>`, `view ` and `?`.
  Expected from features: `""` (files) and `:` from `wb_files`, `@` and `#` from `wb_language`, `term ` from `wb_terminal`, `debug ` from `wb_debug`. Until
  `""` exists, `workbench.action.quickOpen` shows nothing useful.

## Settings

`register_settings(id, title, order, settings)` with `setting_bool/string/number/enum`, or a full schema. Read them with
`platform.configuration_service_get_*`; listen to `configuration.on_did_change_configuration`.

**Set `schema.restricted = true` for every setting that names a program, its arguments, its environment or a script.** Paths of language
servers and tools must have `scope = .Application` or `.Machine`, so that a folder cannot set them at all.

The shell owns `workbench.colorTheme`, `workbench.preferredDarkColorTheme`, `workbench.preferredLightColorTheme`, `workbench.iconTheme`,
`workbench.colorCustomizations` (`{"color id": "#rrggbb", "[Theme Name]": {...}}`), `workbench.reduceMotion` (`on`, `off`, `auto` = as the system) and
`window.closeWhenEmpty`. All of them count in the user settings only.

## Themes (`themes.odin`, `theme_files.odin`, `icon_themes.odin`)

Installed themes are in `application().paths.themes`: `~/Library/Application Support/Hypercode/themes` on macOS. The folder exists after the
start. Each entry is one of:

```
themes/
  my-theme.json              a colour theme alone (.json or .jsonc). Its name is "my-theme"; "displayName" or "name" in it is the label
  publisher.name-1.2.3/      an unpacked VS Code theme extension
    package.json             contributes.themes [{id, label, uiTheme, path}], contributes.iconThemes [{id, label, path}]
    package.nls.json         optional, texts for "%key%"
    themes/..., icons/...    whatever package.json names, relative to it
```

An unpacked `.vsix` works as it is: `extension/package.json` is found too. Names starting with `.` are ignored, so write a theme to `.tmp-...`
and rename it. The value of the settings is `id`, else `label`, else the file name; if two are equal, the later one gets " (folder)".
Colour themes are JSON with comments and `include`; TextMate files (`.tmTheme`) are not read.

- `application_reload_themes() -> ^Promise(struct{})`: call it after adding, changing or removing files, then set the setting. Pickers, the
  values of the settings and the theme on the screen follow. Command: `workbench.action.reloadThemes`.
- `application_installed_themes() -> []Installed_Theme` (`kind`, `name`, `label`, `path`, `folder`, `scheme`): `name` goes into the setting, `folder` is
  the entry to delete. `application().themes.on_did_change_list` fires after a reload.
- A broken file gives a notification, and the theme on the screen stays. If the theme of the settings is broken at the start, the default
  theme shows.
- `application_theme()` is the theme of now with the colours of the user. The pointer is valid until the next `application().themes.on_did_change`
  (`Theme_Change` = `^theming.Theme`).

File icons: `application_icon_theme()` says which theme is in use. With `built_in`, draw with the package `icons`, as before. Else
`application_file_icon(path, kind, expanded, language) -> (Themed_Icon, bool)` finds the icon (`kind`: `.File`, `.Folder`, `.Root_Folder`), and
`themed_icon_apply(el, icon)` shows it in an empty element that has the size of an icon; false or nil = no icon. Hide the arrows of a tree if
`hides_explorer_arrows`. Do all of it again on `application().themes.on_did_change_icons`.

Extensions hand their themes and snippets on with `application_set_extension_contributions` (`extension_data.odin`): folders and files, already
checked by `wb_extensions`. `theme_use(w, name)` makes a colour theme the current one, whatever the system's appearance is.

## Trust

An untrusted folder must not run anything. `workspace_is_trusted(w)`; `w.trust.management.on_did_change_trust`; `workspace_request_trust(w, why) ->
Promise(bool)` asks. `Command_Descriptor.requires_trust` asks before the command runs. Tasks, terminals started by the folder, debuggers, git hooks,
language servers and formatters all check it, also when they start by themselves.

## Programs

`application_shell_environment()` resolves to the variables of the user's login shell ("NAME=value"). Give it to every process you start: from
the Dock, PATH misses Homebrew and the like. It can take seconds, so never wait for it before showing something.

## Editors

Part of `workbench` itself: groups, grid, tabs, text, untitled, diff and image editors, saving, backups, history.

- Open: `w.editors.open(w.editors.data, {resource = uri, options = {...}}, .Active_Group)` resolves with the pane. `open_diff_editor`,
  `file_input_create`, `untitled_input_create` in `editor_inputs.odin`. Current one: `w.editors.active_input`, `active_code_editor`,
  `on_did_active_editor_change`.
- Own editors: embed `Editor_Input` as first field, `editor_input_init`; `register_editor_pane` for its type, `register_editor_opener` for file
  patterns, `register_editor_serializer` to survive a restart. Inputs are reference counted.
- Text files: `editors_of(w).files` (`text_files.odin`): `text_files_register_save_participant`, `text_files_register_content_provider` for virtual
  documents such as `git:`. Edits over several files: `Bulk_Edit_Service` in the services.
- The implementation registers itself with `register_editor_area`. All procedures of `Editor_Area` are set after `.Starting`.
- Colour ids: constants in `workbench_colors_data.odin` (`TAB_*`, `EDITOR_GROUP_*`, `SIDE_BAR_*`, `LIST_*` ...). In CSS: `var(--vscode-tab-activeBackground)`.
  Register CSS with `base_ui.register_widget_css`. Never put unbounded values into class names.

## Status bar, notifications, dialogs, progress

- `item := status_bar_add_entry(w, {name, text = "$(git-branch) main", command, tooltip}, id, .Left, priority)`, then `status_bar_update_entry` and
  `status_bar_remove_entry` (in `destroy`). A higher priority is nearer to the edge.
- `platform.notification_service_info/warn/error(w.services.notification, ...)`, `w.services.notification.prompt` for buttons. `sh_report(w, err)` shows an error
  and ignores cancellation.
- `platform.dialog_service_*(w.services.dialog, ...)`, `w.services.dialog.confirm/prompt/input`, `w.services.file_dialog`. One dialog at a time per window.
- `w.services.progress.with_progress` with a location: `.Notification`, `.Window` (status bar), `.Dialog`, or a view container.

## Closing

`register_close_participant` (every window) or `add_close_participant(w, ...)` (one object; dispose the result). `before_close` resolves with
true to keep the window open; participants are asked one after the other. When nobody objects, `will_close` may save for up to 10 seconds. Both get
the reason: `.Close`, `.Quit`, `.Change_Folder` (another folder, a folder that becomes a workspace, Save Workspace As, also a reload). Then
`destroy` of the features runs, the services end last.

**`.Change_Folder` ends everything in the window, exactly like `.Close`**: terminals, debug sessions and tasks must ask for it too. A later
participant or the user can still object, so `before_close` must not stop, save away or change anything; do that in `will_close` or `destroy`.
Until everybody has agreed nothing else happens: the workspace file is written last, and if that fails the window stays as it was.
`workbench_keeps_workspace(w)` is true while a window closes to go on with the same workspace: storage and backups will be there again.

## Storage

`platform.storage_service_*(w.services.storage, ...)`: scope `.Workspace` belongs to the folder, `.Profile` and `.Application` are shared by all
windows and kept in step. Write in `save_state` or on `storage.on_will_save_state`, not on every change.

## Startup and shutdown (`application.odin`, `window.odin`)

1. `gfx.app_init`, one instance per user (a second one hands over its arguments), main queue.
2. Registrations: `platform`, `ec` colours, context keys and settings, `platform_ui`, `eb`, `editor_contrib`, the shell, the features.
3. Services of the application; user settings; theme; login-shell environment (in the background).
4. For every window: storage, services, trust, settings of the folder; then the native window, document, fonts, zoom, widget and editor
   services, features `.Starting`, parts, `.Ready`, first frame, editors, `.Restored`, `.Eventually`.
5. Quit: every window is asked, then closed; registries end last.

`app` owns `main`, the bundle and the licences, and only calls `application_run({arguments = os.args[1:], register = ...})` with the `register_*`
procedures of all features in one procedure.

## Rules for the package itself

Helpers are file-private; shared ones start with `sh_` (`shell_support.odin`). Everything that outlives a callback comes from `sh_heap()`.

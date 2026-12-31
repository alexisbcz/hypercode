# wb_ext_host

A call to an actor or method that is missing fails in the extension with "Hypercode does not support this part of the VS Code API yet"; it never hangs.
The shapes of all calls are in `upstream/vscode/src/vs/workbench/api/common/extHost.protocol.ts`, upstream's side in `api/browser/mainThread*.ts`.

## How to add an actor

One file `main_<actor>.odin` with a `<actor>_methods` table, set with `x.rpc_set` in `connect` (`service.odin`). State belongs in a struct of `Service` with
`_init`, `_disconnect` (the host is gone: drop what its handles own) and `_destroy`. `listen` subscribes for the life of a connection, `notify` calls the
host, `answer` replies from a promise. Actors in `startup_calls.odin` accept what the host calls at every start; take the actor out there first.

## Next wave

In the order of use to extensions. Each part can be done alone.

1. **Quick pick and input box**, `Main_Quick_Open` ↔ `Ext_Quick_Open`: `$show $setItems $setError $input $createOrUpdate $dispose`; answers go to `$onItemSelected`,
   `$validateInput`, `$onDidAccept`, `$onDidChangeValue`, `$onDidChangeActive`, `$onDidChangeSelection`, `$onDidTriggerButton`, `$onDidTriggerItemButton`, `$onDidHide`.
   The widget is `platform_ui/quick_input_service.odin`.
2. **Progress**, `Main_Progress` ↔ `Ext_Progress`: `$startProgress $progressReport $progressEnd`, cancel with `$acceptProgressCanceled`. `platform.Progress_Service` is there.
   Until then the work of `withProgress` runs, without a sign of it.
3. **Secrets**, `Main_Secret_State` ↔ `Ext_Secret_State`: `$getPassword $setPassword $deletePassword $getKeys`, event `$onDidChangePassword`. Needs the macOS keychain;
   nothing in the product uses it yet. `context.secrets` fails until then. Never fall back to a plain file.
4. **File dialogs**, `Main_Dialogs` ↔ (answers only): `$showOpenDialog $showSaveDialog`. The native dialogs are in `gfx`.
5. **Tabs**, `Main_Editor_Tabs` ↔ `Ext_Editor_Tabs`: `$moveTab $closeTab $closeGroup`, and `$acceptEditorTabModel`, `$acceptTabGroupUpdate`, `$acceptTabOperation` from the
   groups of the editor area. `window.tabGroups` is empty until then.
6. **Language features**, `Main_Language_Features` ↔ `Ext_Language_Features`: 36 `$register…` calls, `$unregister`, `$emit…Event`, `$setLanguageConfiguration`. Each puts a provider into
   `w.editor_services.features`; the widgets are in `editor_contrib`, and `editor_lsp` shows how a provider answers. Can be split:
   a. hover, definition, declaration, implementation, type definition, references, document highlights, links, symbols, workspace symbols (`$registerNavigateTypeSupport`);
   b. completions with `$resolveCompletionItem` and `$releaseCompletionItems`, signature help, inline completions, code actions, rename, formatting (document, range, on type);
   c. code lenses, inlay hints, colours, folding, selection ranges, linked editing, semantic tokens, drop and paste;
   d. call and type hierarchy: the editor has no view for them (see `wb_language.md`);
   e. `$setLanguageConfiguration` (comments, brackets, indentation, word pattern) through `language_configuration_registry_register`.
   The `vscode.execute…Provider` commands (upstream `extHostApiCommands.ts` calls `_execute…` commands of the editor) belong to the same work: none exists yet.
7. **Tree views**, `Main_Tree_Views` ↔ `Ext_Tree_Views`: `$registerTreeViewDataProvider $refresh $reveal $setMessage $setTitle $setBadge $resolveDropFileData $disposeTree`,
   `$getChildren`, `$setExpanded`, `$setSelection`, `$setFocus`, `$setVisible`, `$resolve`. Needs `contributes.views`, `viewsContainers` and `viewsWelcome` first
   (`wb.register_view_container`, `wb.register_view`), and the menus `view/item/context` and `view/item/inline`. Widget: `trees`.
8. **Source control**, `Main_SCM` ↔ `Ext_SCM`: providers, groups, resource states, the input box, plus `Main_Quick_Diff`. `wb_scm` knows only its own Git model; it needs a provider in
   between first.
9. **File decorations**, `Main_Decorations` ↔ `Ext_Decorations`: `$registerDecorationProvider $unregisterDecorationProvider $onDidChange`, `$provideFileDecorations`. Joins in
   `src/app/features.odin`, where `wb_files` asks for decorations.
10. **Terminals**, `Main_Terminal_Service` ↔ `Ext_Terminal_Service`: 22 methods; first `$createTerminal $dispose $hide $show $sendText` with `$acceptTerminalOpened/Closed/ProcessId`,
    then terminals of extensions (`$sendProcessData …`), profiles, links, the environment collection. `Main_Terminal_Shell_Integration` after that. Base: `wb_terminal.terminal_create`.
11. **Tasks**, `Main_Task` ↔ `Ext_Task`: `$createTaskId $registerTaskProvider $unregisterTaskProvider $fetchTasks $getTaskExecution $executeTask $terminateTask $customExecutionComplete`, and
    `$onDidStartTask`, `$onDidStartTaskProcess`, `$onDidEndTaskProcess`, `$OnDidEndTask`. Needs `contributes.taskDefinitions` and `problemMatchers`. Base: `wb_terminal/task_service.odin`.
12. **Debugging**, `Main_Debug_Service` ↔ `Ext_Debug_Service`: configuration providers, adapter factories, sessions, breakpoints, console. Needs `contributes.debuggers` and `breakpoints`.
    Base: `wb_debug`, `dap`; inline adapters send their messages through `$acceptDAMessage`.
13. **Webviews**, `Main_Webviews`, `Main_Webview_Panels`, `Main_Webview_Views`, `Main_Custom_Editors`: need a browser view inside the window, which the product does not have. Decide that first.
14. **Testing**, `Main_Testing` ↔ `Ext_Testing`: 22 methods; there is no test view yet.
15. **Text search**, `workspace.findTextInFiles` (proposed API): `Main_Workspace.$startTextSearch` with `wb_search`; providers through `Main_Search`.
16. **Smaller**: `Main_Authentication` (accounts), `Main_Comments`, `Main_Timeline`, `Main_Label_Service`, `Main_Uri_Openers`, `Main_Theming` (`$onColorThemeChange` tells
    the kind of the theme), `Main_Download_Service`.

Not planned: chat, language models, MCP, notebooks, interactive windows, speech, sharing, tunnels, embeddings, power, browsers. Extensions get a clear error.

## Gaps in the actors that exist

- **Commands and menus**: places that work are the palette, `editor/context`, `editor/title` (with `run` and `context`), `explorer/context`, `view/title` and the four `scm/…`
  places. No submenus, no other places (`editor/lineNumber/context`, `terminal/…`, `debug/…`, `comments/…`, `keybinding` hints of them). Icons only as `$(name)`, not as files.
- **Configuration**: settings of one language can be written for the user only, not into a folder or workspace.
- **Documents**: a file with an encoding that the editor does not have (other than UTF-8, UTF-8 with BOM, UTF-16 LE and BE) does not open. Very large files
  are not shared with the host, as upstream. The diff pane is no code editor, so `activeTextEditor` is undefined after `vscode.diff`.
- **File systems of extensions** (`registerFileSystemProvider`): their files open read-only through `$readFile`. Nothing writes, lists, watches or searches them, and the
  explorer cannot show them. Needs an asynchronous provider in `platform.File_Service` that calls `Ext_File_System`.
- **File events**: `onWillCreate/Rename/DeleteFiles` never fire, because the file service has no hook before an operation. `onDid…` also fires for operations of the editor
  that upstream would not tell.
- **Editors**: no `diffInformation`; snippets do not know the clipboard; a drop gives no file contents.
- **Status bar**: a command gets only its first argument; a tooltip that is provided later and the accessibility role are ignored. No language status items.
- **Output**: no filter, no log levels per channel, no links in the text, and after a crash the channels of the old host go.
- **Windows and links**: `env.openExternal` works; a link `hypercode://publisher.name/…` from the system is not passed on yet (`open_extension_url` is ready for it).
- **Languages**: `$computeFullSyntaxHighlighting` is missing. No language packs. `vscode.extensions.all` has no built-in language extensions, so an extension that
  reads their `language-configuration.json` finds nothing (Better Comments 3.2 runs, but colours no comment).
- **Network**: `$resolveProxy` answers "no proxy", `$loadCertificates` none.

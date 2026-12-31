# Gaps: editor_lsp

Status: tried on macOS with the servers that `docs/BUGS.md` names.

## Not supported

- Documents without a file (`untitled:`, `git:` and others): they get no language server.
- Several servers for one language: only the first installed one of the list runs.
- A preview of workspace edits: there is a hook for it (`workspace_edit_service_set_preview_handler`) and the conflict detector, but no UI. Without a preview, edits that need confirmation ask the `confirm` hook, or are refused.
- Semantic token deltas for servers that count positions in UTF-8 or UTF-32: they are asked for the full tokens.
- Notebooks, call and type hierarchy, inline values: see `lsp.md`.
- `ec.Code_Action_Context` has no markers. The diagnostics that a server gets with a code action request are the ones it reported for the range.
- Commands that a server expects its VS Code extension to carry out: only `_css.applyCodeAction` is known, as an edit.

## Limits

- Two projects of the same server, one inside of the other: documents of the inner one match the providers of both. Only the server that has the document open is asked.
- Looking for a server (`PATH`) and for the root of a project checks for files on the main thread. Found commands are remembered.
- A server gets one workspace folder, its root. If the folders of the workspace change, documents move to other servers.
- Roots that contain the home folder are not watched for file changes.
- Files over 20 MB are not loaded to convert positions of UTF-8 servers, and files over 256 MB are not opened for an edit.

## Workspace edits

- Every target is checked against the workspace folders, by name and by real path. The check happens once, before the edit: a link that somebody creates after it is not noticed, and undo and redo do not check again.
- Files that were not open are written at once. They are opened as plain text, without a language, and without save participants.
- Undoing a deletion brings back the bytes of a file up to 64 MB, not its permissions or times. Folders and larger files do not come back; they are in the trash if there is one.
- Cursors, snippets and minimal edits need the hooks `apply_in_editor`, `get_selections` and `snippet_to_text`. Without them a snippet is inserted as written.
- After a failed `workspace/applyEdit` the server gets the reason, but not `failedChange`.
- `Workspace_File_Edit_Options.overwrite` cannot tell "not set" from false.
- File edits that servers answer with (`willRenameFiles` and others) are applied without the question that vscode asks first. Edits outside of the workspace still ask.
- `Workspace_Edit_Service` must outlive the undo stacks: after its end, its elements cannot open or change files.

## Different from upstream

- Settings of servers come from the user's own settings only, and `workspace/configuration` is answered from them.
- Server messages are plain text. Links to outside always ask, and `command:` links are refused.
- No server runs in a workspace that is not trusted.
- An undo of several file operations runs in the opposite order; upstream keeps the order. Replacing a file by a file operation can be undone.
- All text edits are checked for versions and overlaps before the first one is made.
- Servers are not asked about file operations that are part of their own answer to such a question.

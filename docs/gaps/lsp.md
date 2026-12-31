# Gaps: lsp

Status: tried on macOS with the servers that `docs/BUGS.md` names.

## Left to the next wave

- The adapters from protocol types to editor providers, and their conversions (`common.ts`, the mapping half of every `*Feature.ts`). Client capabilities, document selectors, requests and results are here.
- A pool that keeps one `Client` per server and project root, and closes it when unused.
- The adapters must honour what `client_capabilities.odin` announces beyond upstream: snippets, insert/replace edits, label details, list defaults (`completion_result_items`), insert text modes, colours, linked editing, workspace edits with file operations and change annotations.

## Not supported

- Transports other than stdio (sockets, pipes, and upstream's WebSocket, worker and iframe transports).
- Notebook documents, call and type hierarchy, monikers, inline values and inline completions: types and requests exist, but they are not announced to the server and nothing drives them. Upstream has no adapters for them either.
- `workspace/diagnostic`: never requested; only open documents are asked for (`textDocument/diagnostic`).
- Partial results (`partialResultToken`): not sent. Work-done progress is supported.
- File watching itself: the editor reports events with `client_did_change_watched_files`.

## Different from upstream

- URIs are sent encoded and in their own case. Upstream sends them lower-cased and unencoded. Lookup ignores the encoding, and the case except on Linux.
- Documents open and change the way the server's sync options say (open/close, full, incremental, none). Upstream always sends increments.
- A server may choose UTF-8 or UTF-32 positions. Changes are then converted with a copy of the non-ASCII lines. Positions in documents that are not open cannot be converted without their text; `text_document_synchronizer_translate_back_range` returns `nil` for those.
- Diagnostics are events in protocol types instead of editor markers. Pulled ones also cover related documents. When the server stops, all its diagnostics are taken back.
- Registrations for unknown methods are accepted and recorded; upstream throws.
- A dynamic registration of `textDocument/semanticTokens` counts as `textDocument/semanticTokens/full`.
- Static save, file operation and workspace folder options are registered too.
- Malformed parts of an answer are dropped and reported, except in edits: a malformed edit rejects the whole answer.
- An optional field that may also be `null` is `Maybe(T)`: missing and `null` read the same.
- Added, as upstream has none of it: process handling, restart with back-off, shutdown, time limits, log, configuration, workspace folders, file operations, progress, saving events, server definitions.

## Limits

- The server list has definitions for languages that Monaco does not define (`odin`, `zig`). They start working when the editor registers those language ids.
- Commands, arguments, root markers and settings of the built-in servers were written from memory of their documentation. None was started.
- Five crashes in three minutes stop the restarts until `client_start` is called.

## Windows

- Checked on Windows Server 2025 by `scripts/windows_sys_test`.
- There is no SIGTERM: a server that shall end gets the end of its input, and its job is ended 3 seconds later.

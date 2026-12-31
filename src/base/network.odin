// Ported from vscode/src/vs/base/common/network.ts (MIT)
package base

import "core:strings"

SCHEMAS_IN_MEMORY :: "inmemory" // models that exist in memory only and have no correspondence on a server or such
SCHEMAS_VSCODE :: "vscode" // setting files
SCHEMAS_INTERNAL :: "private" // internal private files
SCHEMAS_HTTP :: "http"
SCHEMAS_HTTPS :: "https"
SCHEMAS_FILE :: "file"
SCHEMAS_MAILTO :: "mailto"
SCHEMAS_UNTITLED :: "untitled"
SCHEMAS_DATA :: "data"
SCHEMAS_COMMAND :: "command"
SCHEMAS_TMP :: "tmp" // temporary resources
SCHEMAS_WALK_THROUGH :: "walkThrough"
SCHEMAS_WALK_THROUGH_SNIPPET :: "walkThroughSnippet"
SCHEMAS_VSLS :: "vsls" // live share
SCHEMAS_VSCODE_REMOTE :: "vscode-remote"
SCHEMAS_VSCODE_REMOTE_RESOURCE :: "vscode-remote-resource"
SCHEMAS_VSCODE_MANAGED_REMOTE_RESOURCE :: "vscode-managed-remote-resource"
SCHEMAS_VSCODE_FILE_RESOURCE :: "vscode-file" // the application's own files
SCHEMAS_VSCODE_NOTEBOOK_CELL :: "vscode-notebook-cell"
SCHEMAS_VSCODE_CHAT_CODE_BLOCK :: "vscode-chat-code-block"
SCHEMAS_VSCODE_CHAT_CODE_COMPARE_BLOCK :: "vscode-chat-code-compare-block"
SCHEMAS_VSCODE_TERMINAL :: "vscode-terminal"
SCHEMAS_VSCODE_USER_DATA :: "vscode-userdata"
SCHEMAS_VSCODE_SOURCE_CONTROL :: "vscode-scm" // the commit input's text document
SCHEMAS_ACCESSIBLE_VIEW :: "accessible-view"

// Upstream has more schemes; these are the ones that the ported files use.

// `target` is a uri or the string of one.
matches_scheme_uri :: proc(target: Uri, scheme: string) -> bool {
	return equals_ignore_case(target.scheme, scheme)
}
matches_scheme_string :: proc(target: string, scheme: string) -> bool {
	return starts_with_ignore_case(target, strings.concatenate({scheme, ":"}, context.temp_allocator))
}
matches_scheme :: proc {
	matches_scheme_uri,
	matches_scheme_string,
}

matches_some_scheme_uri :: proc(target: Uri, schemes: ..string) -> bool {
	for scheme in schemes do if matches_scheme_uri(target, scheme) do return true
	return false
}
matches_some_scheme_string :: proc(target: string, schemes: ..string) -> bool {
	for scheme in schemes do if matches_scheme_string(target, scheme) do return true
	return false
}
matches_some_scheme :: proc {
	matches_some_scheme_uri,
	matches_some_scheme_string,
}

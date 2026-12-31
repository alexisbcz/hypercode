// Ported from vscode/src/vs/editor/common/languages/modesRegistry.ts (MIT)
//
// The global `ModesRegistry` is a part of Languages_Registry here: there is one registry, created with the language service.
package editor_common

import "hc:base"

PLAINTEXT_LANGUAGE_ID :: "plaintext"
PLAINTEXT_EXTENSION :: ".txt"

@(private)
PLAINTEXT_LANGUAGE := Language_Extension_Point {
	id         = PLAINTEXT_LANGUAGE_ID,
	extensions = {PLAINTEXT_EXTENSION},
	aliases    = []string{"Plain Text", "text"},
	mimetypes  = {base.MIMES_TEXT},
}

Language_Default_Setting :: struct {
	language_id: string,
	key:         string,
	value:       base.Js_Value,
}

// `registerDefaultConfigurations`: defaults that differ by language. The application gives them to the configuration registry.
LANGUAGE_DEFAULT_SETTINGS := [?]Language_Default_Setting {
	{PLAINTEXT_LANGUAGE_ID, "editor.unicodeHighlight.ambiguousCharacters", false},
	{PLAINTEXT_LANGUAGE_ID, "editor.unicodeHighlight.invisibleCharacters", false},
	{"go", "editor.insertSpaces", false},
	{"makefile", "editor.insertSpaces", false},
	{"shellscript", "files.eol", "\n"},
	{"yaml", "editor.insertSpaces", true},
	{"yaml", "editor.tabSize", f64(2)},
}

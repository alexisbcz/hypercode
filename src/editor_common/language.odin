// Ported from vscode/src/vs/editor/common/languages/language.ts (MIT)
// `ILanguageService` is `^Language_Service` (language_service.odin).
package editor_common

import "hc:base"

// What is known about a language without opening a file. Several definitions with the same id are merged.
Language_Extension_Point :: struct {
	id:                string,
	extensions:        []string,
	filenames:         []string,
	filename_patterns: []string, // glob patterns
	first_line:        string, // a regular expression
	aliases:           Maybe([]string), // nil: the id is the name, empty: the language has no name, so pickers do not show it
	mimetypes:         []string,
	is_primary:        bool, // upstream: `configuration` is given. The extensions of this definition come first
	highlights_name:   string, // the language of package `highlights` that colours it; "" = the same as the id
	icon:              Maybe(Language_Icon),
}

Language_Icon :: struct {
	light: base.Uri,
	dark:  base.Uri,
}

Language_Name_Id_Pair :: struct {
	language_name: string,
	language_id:   string,
}

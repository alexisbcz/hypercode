// What the installed extensions give to services that read files themselves: folders with themes, and files with snippets. The feature
// that knows the extensions (wb_extensions) sets it; this package and the features only read it. Written for Hypercode.
package workbench

import "hc:base"

Extension_Snippets :: struct {
	path:      string, // absolute
	languages: []string, // for which languages; empty = the file says it, as in a .code-snippets file
	extension: string, // its name, for people
}

Extension_Contributions :: struct {
	theme_folders: []string, // absolute folders with a package.json that has "themes" or "iconThemes"
	snippets:      []Extension_Snippets,
}

@(private = "file")
contributions: Extension_Contributions

// After application_set_extension_contributions. The themes do not follow by themselves: application_reload_themes.
application_on_did_change_extension_contributions: base.Emitter(struct{})

// Everything in `c` has to live until the process ends: jobs read it. The first call comes while the features are registered, before
// the themes are read.
application_set_extension_contributions :: proc(c: Extension_Contributions) {
	contributions = c
	base.fire(&application_on_did_change_extension_contributions, struct{}{})
}

application_extension_contributions :: proc() -> Extension_Contributions {return contributions}

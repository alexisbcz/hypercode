// Ported from vscode/src/vs/platform/action/common/action.ts and actionCommonCategories.ts (MIT)
package platform

import "hc:base"

// `original` is the English text; empty means the same as `value`, since the user interface is English only.
Localized_String :: struct {
	value:    string,
	original: string,
}

localized_string_original :: proc(s: Localized_String) -> string {
	return s.original if s.original != "" else s.value
}

Command_Action_Title :: struct {
	using text:     Localized_String,
	mnemonic_title: string, // with a mnemonic like "&&Open"; "" when absent
}

// The short form for a plain string.
command_title :: proc(value: string, mnemonic_title := "") -> Command_Action_Title {
	return {{value = value}, mnemonic_title}
}

Icon_Path :: struct {
	dark:  Maybe(base.Uri),
	light: Maybe(base.Uri),
	tint:  bool,
}

Icon :: union {
	base.Theme_Icon,
	Icon_Path,
}

// How an action looks while it is toggled. Only `condition` is required; upstream's bare expression is the same without the
// other fields.
Command_Action_Toggle_Info :: struct {
	condition:      ^Context_Key_Expression,
	icon:           Icon,
	tooltip:        string,
	title:          string, // e.g. for a checked action
	mnemonic_title: string,
}

Command_Action_Source :: struct {
	id:    string,
	title: string,
}

// All strings are borrowed: they must outlive the menu item or action that uses the command action.
Command_Action :: struct {
	id:           string,
	title:        Command_Action_Title,
	short_title:  Maybe(Command_Action_Title),
	metadata:     ^Command_Metadata,
	category:     Localized_String, // empty when absent
	tooltip:      string,
	icon:         Icon,
	source:       Maybe(Command_Action_Source),
	precondition: ^Context_Key_Expression, // what must be true for the command to be enabled
	toggled:      Command_Action_Toggle_Info, // nil condition: cannot be toggled
}

CATEGORY_VIEW :: Localized_String{value = "View"}
CATEGORY_HELP :: Localized_String{value = "Help"}
CATEGORY_TEST :: Localized_String{value = "Test"}
CATEGORY_FILE :: Localized_String{value = "File"}
CATEGORY_PREFERENCES :: Localized_String{value = "Preferences"}
CATEGORY_DEVELOPER :: Localized_String{value = "Developer"}

// Ported from vscode/src/vs/platform/theme/browser/defaultStyles.ts (MIT)
// Styles that follow the theme through CSS variables. Upstream's getXxxStyles(override) is a copy with some fields replaced:
//   styles := DEFAULT_LIST_STYLES; styles.list_background = "var(--vscode-quickInput-background)"
// platform.as_css_variable makes the text for a colour id that is not a constant.
package platform_ui

import "hc:base_ui"

DEFAULT_KEYBINDING_LABEL_STYLES :: base_ui.Keybinding_Label_Styles {
	keybinding_label_background    = "var(--vscode-keybindingLabel-background)",
	keybinding_label_foreground    = "var(--vscode-keybindingLabel-foreground)",
	keybinding_label_border        = "var(--vscode-keybindingLabel-border)",
	keybinding_label_bottom_border = "var(--vscode-keybindingLabel-bottomBorder)",
	keybinding_label_shadow        = "var(--vscode-widget-shadow)",
}

DEFAULT_BUTTON_STYLES :: base_ui.Button_Styles {
	button_foreground                 = "var(--vscode-button-foreground)",
	button_separator                  = "var(--vscode-button-separator)",
	button_background                 = "var(--vscode-button-background)",
	button_hover_background           = "var(--vscode-button-hoverBackground)",
	button_secondary_foreground       = "var(--vscode-button-secondaryForeground)",
	button_secondary_background       = "var(--vscode-button-secondaryBackground)",
	button_secondary_hover_background = "var(--vscode-button-secondaryHoverBackground)",
	button_secondary_border           = "var(--vscode-button-secondaryBorder)",
	button_border                     = "var(--vscode-button-border)",
}

DEFAULT_PROGRESS_BAR_STYLES :: base_ui.Progress_Bar_Options {
	progress_bar_background = "var(--vscode-progressBar-background)",
}

DEFAULT_TOGGLE_STYLES :: base_ui.Toggle_Styles {
	input_active_option_border     = "var(--vscode-inputOption-activeBorder)",
	input_active_option_foreground = "var(--vscode-inputOption-activeForeground)",
	input_active_option_background = "var(--vscode-inputOption-activeBackground)",
}

DEFAULT_RADIO_STYLES :: base_ui.Radio_Styles {
	active_foreground         = "var(--vscode-radio-activeForeground)",
	active_background         = "var(--vscode-radio-activeBackground)",
	active_border             = "var(--vscode-radio-activeBorder)",
	inactive_foreground       = "var(--vscode-radio-inactiveForeground)",
	inactive_background       = "var(--vscode-radio-inactiveBackground)",
	inactive_border           = "var(--vscode-radio-inactiveBorder)",
	inactive_hover_background = "var(--vscode-radio-inactiveHoverBackground)",
}

DEFAULT_CHECKBOX_STYLES :: base_ui.Checkbox_Styles {
	checkbox_background          = "var(--vscode-checkbox-background)",
	checkbox_border              = "var(--vscode-checkbox-border)",
	checkbox_foreground          = "var(--vscode-checkbox-foreground)",
	checkbox_disabled_background = "var(--vscode-checkbox-disabled-background)",
	checkbox_disabled_foreground = "var(--vscode-checkbox-disabled-foreground)",
}

DEFAULT_DIALOG_STYLES :: base_ui.Dialog_Styles {
	dialog_background       = "var(--vscode-editorWidget-background)",
	dialog_foreground       = "var(--vscode-editorWidget-foreground)",
	dialog_shadow           = "var(--vscode-widget-shadow)",
	dialog_border           = "var(--vscode-widget-border)",
	error_icon_foreground   = "var(--vscode-problemsErrorIcon-foreground)",
	warning_icon_foreground = "var(--vscode-problemsWarningIcon-foreground)",
	info_icon_foreground    = "var(--vscode-problemsInfoIcon-foreground)",
	text_link_foreground    = "var(--vscode-textLink-foreground)",
}

DEFAULT_INPUT_BOX_STYLES :: base_ui.Input_Box_Styles {
	input_background                    = "var(--vscode-input-background)",
	input_foreground                    = "var(--vscode-input-foreground)",
	input_border                        = "var(--vscode-input-border)",
	input_validation_info_border        = "var(--vscode-inputValidation-infoBorder)",
	input_validation_info_background    = "var(--vscode-inputValidation-infoBackground)",
	input_validation_info_foreground    = "var(--vscode-inputValidation-infoForeground)",
	input_validation_warning_border     = "var(--vscode-inputValidation-warningBorder)",
	input_validation_warning_background = "var(--vscode-inputValidation-warningBackground)",
	input_validation_warning_foreground = "var(--vscode-inputValidation-warningForeground)",
	input_validation_error_border       = "var(--vscode-inputValidation-errorBorder)",
	input_validation_error_background   = "var(--vscode-inputValidation-errorBackground)",
	input_validation_error_foreground   = "var(--vscode-inputValidation-errorForeground)",
}

DEFAULT_COUNT_BADGE_STYLES :: base_ui.Count_Badge_Styles {
	badge_background = "var(--vscode-badge-background)",
	badge_foreground = "var(--vscode-badge-foreground)",
	badge_border     = "var(--vscode-contrastBorder)",
}

DEFAULT_BREADCRUMBS_WIDGET_STYLES :: base_ui.Breadcrumbs_Widget_Styles {
	breadcrumbs_background                     = "var(--vscode-breadcrumb-background)",
	breadcrumbs_foreground                     = "var(--vscode-breadcrumb-foreground)",
	breadcrumbs_hover_foreground               = "var(--vscode-breadcrumb-focusForeground)",
	breadcrumbs_focus_foreground               = "var(--vscode-breadcrumb-focusForeground)",
	breadcrumbs_focus_and_selection_foreground = "var(--vscode-breadcrumb-activeSelectionForeground)",
}

DEFAULT_LIST_STYLES :: base_ui.List_Styles {
	list_focus_background                   = "var(--vscode-list-focusBackground)",
	list_focus_foreground                   = "var(--vscode-list-focusForeground)",
	list_focus_outline                      = "var(--vscode-list-focusOutline)",
	list_active_selection_background        = "var(--vscode-list-activeSelectionBackground)",
	list_active_selection_foreground        = "var(--vscode-list-activeSelectionForeground)",
	list_active_selection_icon_foreground   = "var(--vscode-list-activeSelectionIconForeground)",
	list_focus_and_selection_outline        = "var(--vscode-list-focusAndSelectionOutline)",
	list_focus_and_selection_background     = "var(--vscode-list-activeSelectionBackground)",
	list_focus_and_selection_foreground     = "var(--vscode-list-activeSelectionForeground)",
	list_inactive_selection_background      = "var(--vscode-list-inactiveSelectionBackground)",
	list_inactive_selection_icon_foreground = "var(--vscode-list-inactiveSelectionIconForeground)",
	list_inactive_selection_foreground      = "var(--vscode-list-inactiveSelectionForeground)",
	list_inactive_focus_background          = "var(--vscode-list-inactiveFocusBackground)",
	list_inactive_focus_outline             = "var(--vscode-list-inactiveFocusOutline)",
	list_hover_background                   = "var(--vscode-list-hoverBackground)",
	list_hover_foreground                   = "var(--vscode-list-hoverForeground)",
	list_drop_over_background               = "var(--vscode-list-dropBackground)",
	list_drop_between_background            = "var(--vscode-list-dropBetweenBackground)",
	list_selection_outline                  = "var(--vscode-contrastActiveBorder)",
	list_hover_outline                      = "var(--vscode-contrastActiveBorder)",
	tree_indent_guides_stroke               = "var(--vscode-tree-indentGuidesStroke)",
	tree_inactive_indent_guides_stroke      = "var(--vscode-tree-inactiveIndentGuidesStroke)",
	tree_sticky_scroll_shadow               = "var(--vscode-scrollbar-shadow)",
	table_columns_border                    = "var(--vscode-tree-tableColumnsBorder)",
	table_odd_rows_background_color         = "var(--vscode-tree-tableOddRowsBackground)",
}

DEFAULT_SELECT_BOX_STYLES :: base_ui.Select_Box_Styles {
	select_background                       = "var(--vscode-dropdown-background)",
	select_list_background                  = "var(--vscode-dropdown-listBackground)",
	select_foreground                       = "var(--vscode-dropdown-foreground)",
	decorator_right_foreground              = "var(--vscode-pickerGroup-foreground)",
	select_border                           = "var(--vscode-dropdown-border)",
	focus_border                            = "var(--vscode-focusBorder)",
	list_focus_background                   = "var(--vscode-quickInputList-focusBackground)",
	list_inactive_selection_icon_foreground = "var(--vscode-quickInputList-focusIconForeground)",
	list_focus_foreground                   = "var(--vscode-quickInputList-focusForeground)",
	list_focus_outline                      = "var(--vscode-contrastActiveBorder, rgba(0, 0, 0, 0))",
	list_hover_background                   = "var(--vscode-list-hoverBackground)",
	list_hover_foreground                   = "var(--vscode-list-hoverForeground)",
	list_hover_outline                      = "var(--vscode-contrastActiveBorder)",
	select_list_border                      = "var(--vscode-editorWidget-border)",
}

DEFAULT_MENU_STYLES :: base_ui.Menu_Styles {
	shadow_color                       = "var(--vscode-widget-shadow)",
	border_color                       = "var(--vscode-menu-border, var(--vscode-editorWidget-border))",
	foreground_color                   = "var(--vscode-menu-foreground)",
	background_color                   = "var(--vscode-menu-background)",
	selection_foreground_color         = "var(--vscode-menu-selectionForeground, var(--vscode-menu-foreground))",
	selection_background_color         = "var(--vscode-menu-selectionBackground)",
	selection_border_color             = "var(--vscode-menu-selectionBorder)",
	separator_color                    = "var(--vscode-menu-separatorBackground)",
	scrollbar_shadow                   = "var(--vscode-scrollbar-shadow)",
	scrollbar_slider_background        = "var(--vscode-scrollbarSlider-background)",
	scrollbar_slider_hover_background  = "var(--vscode-scrollbarSlider-hoverBackground)",
	scrollbar_slider_active_background = "var(--vscode-scrollbarSlider-activeBackground)",
}

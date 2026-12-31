// Ported from vscode/src/vs/platform/theme/common/theme.ts (MIT)
package platform

Color_Scheme :: enum u8 {
	Dark,
	Light,
	High_Contrast_Dark,
	High_Contrast_Light,
}

// The class names of upstream's theme selectors.
Theme_Type_Selector :: enum u8 {
	Vs,
	Vs_Dark,
	Hc_Black,
	Hc_Light,
}

@(rodata)
COLOR_SCHEME_NAMES := [Color_Scheme]string {
	.Dark                = "dark",
	.Light               = "light",
	.High_Contrast_Dark  = "hcDark",
	.High_Contrast_Light = "hcLight",
}

@(rodata)
THEME_TYPE_SELECTOR_NAMES := [Theme_Type_Selector]string {
	.Vs       = "vs",
	.Vs_Dark  = "vs-dark",
	.Hc_Black = "hc-black",
	.Hc_Light = "hc-light",
}

is_high_contrast :: proc(scheme: Color_Scheme) -> bool {
	return scheme == .High_Contrast_Dark || scheme == .High_Contrast_Light
}

is_dark :: proc(scheme: Color_Scheme) -> bool {
	return scheme == .Dark || scheme == .High_Contrast_Dark
}

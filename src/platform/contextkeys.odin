// Ported from vscode/src/vs/platform/contextkey/common/contextkeys.ts (MIT)
package platform

import "hc:base"

IS_MAC_CONTEXT := Raw_Context_Key{key = "isMac", default_value = base.IS_MACINTOSH, description = "Whether the operating system is macOS"}
IS_LINUX_CONTEXT := Raw_Context_Key{key = "isLinux", default_value = base.IS_LINUX, description = "Whether the operating system is Linux"}
IS_WINDOWS_CONTEXT := Raw_Context_Key{key = "isWindows", default_value = base.IS_WINDOWS, description = "Whether the operating system is Windows"}
IS_CHROME_OS_CONTEXT := Raw_Context_Key{key = "isChromeOS", default_value = false, description = "Whether the operating system is ChromeOS"}
IS_WEB_CONTEXT := Raw_Context_Key{key = "isWeb", default_value = false, description = "Whether the platform is a web browser"}
IS_MAC_NATIVE_CONTEXT := Raw_Context_Key{key = "isMacNative", default_value = base.IS_MACINTOSH, description = "Whether the operating system is macOS on a non-browser platform"}
IS_IOS_CONTEXT := Raw_Context_Key{key = "isIOS", default_value = false, description = "Whether the operating system is iOS"}
IS_MOBILE_CONTEXT := Raw_Context_Key{key = "isMobile", default_value = false, description = "Whether the platform is a mobile web browser"}
IS_DEVELOPMENT_CONTEXT := Raw_Context_Key{key = "isDevelopment", default_value = false, hide = true}
PRODUCT_QUALITY_CONTEXT := Raw_Context_Key{key = "productQualityType", default_value = "", description = "Quality type of the product"}

INPUT_FOCUSED_CONTEXT_KEY :: "inputFocus"
INPUT_FOCUSED_CONTEXT := Raw_Context_Key{key = INPUT_FOCUSED_CONTEXT_KEY, default_value = false, description = "Whether keyboard focus is inside an input box"}

// Call once at startup.
register_common_context_keys :: proc() {
	register_raw_context_keys(
		&IS_MAC_CONTEXT, &IS_LINUX_CONTEXT, &IS_WINDOWS_CONTEXT, &IS_CHROME_OS_CONTEXT, &IS_WEB_CONTEXT, &IS_MAC_NATIVE_CONTEXT,
		&IS_IOS_CONTEXT, &IS_MOBILE_CONTEXT, &IS_DEVELOPMENT_CONTEXT, &PRODUCT_QUALITY_CONTEXT, &INPUT_FOCUSED_CONTEXT,
		&CONTEXT_ACCESSIBILITY_MODE_ENABLED,
	)
}

// Ported from vscode/src/vs/base/common/platform.ts (MIT)
package base

LANGUAGE_DEFAULT :: "en"

IS_WINDOWS :: ODIN_OS == .Windows
IS_MACINTOSH :: ODIN_OS == .Darwin
IS_LINUX :: ODIN_OS == .Linux

Operating_System :: enum u8 {
	Windows,
	Macintosh,
	Linux,
}

when IS_MACINTOSH {
	OS :: Operating_System.Macintosh
} else when IS_WINDOWS {
	OS :: Operating_System.Windows
} else {
	OS :: Operating_System.Linux
}

// The language of the user interface, in lower case (e.g. zh-tw). The app may set these before it creates any UI; the
// strings must stay valid.
language := LANGUAGE_DEFAULT

// The locale of the operating system for dates and numbers, independent of the UI language.
platform_locale := LANGUAGE_DEFAULT

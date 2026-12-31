// Ported from vscode/src/vs/base/common/severity.ts (MIT)
package base

Severity :: enum u8 {
	Ignore,
	Info,
	Warning,
	Error,
}

// Parses 'error', 'warning', 'warn', 'info' in all casings and falls back to ignore.
severity_from_value :: proc(value: string) -> Severity {
	switch {
	case equals_ignore_case("error", value): return .Error
	case equals_ignore_case("warning", value), equals_ignore_case("warn", value): return .Warning
	case equals_ignore_case("info", value): return .Info
	}
	return .Ignore
}

severity_to_string :: proc(severity: Severity) -> string {
	switch severity {
	case .Error: return "error"
	case .Warning: return "warning"
	case .Info: return "info"
	case .Ignore:
	}
	return "ignore"
}

// Ported from vscode/src/vs/platform/markers/common/markers.ts (MIT)
package platform

import "core:fmt"
import "core:strings"
import "hc:base"

Marker_Tag :: enum u8 {
	Unnecessary = 1,
	Deprecated  = 2,
}

// The values are bits, see Marker_Read_Options.severities.
Marker_Severity :: enum u8 {
	Hint    = 1,
	Info    = 2,
	Warning = 4,
	Error   = 8,
}

// Most severe first.
marker_severity_compare :: proc(a, b: Marker_Severity) -> int {
	return int(b) - int(a)
}

marker_severity_to_string :: proc(a: Marker_Severity) -> string {
	switch a {
	case .Error: return "Error"
	case .Warning: return "Warning"
	case .Info: return "Info"
	case .Hint:
	}
	return ""
}

marker_severity_to_string_plural :: proc(a: Marker_Severity) -> string {
	switch a {
	case .Error: return "Errors"
	case .Warning: return "Warnings"
	case .Info: return "Infos"
	case .Hint:
	}
	return ""
}

marker_severity_from_severity :: proc(severity: base.Severity) -> Marker_Severity {
	switch severity {
	case .Error: return .Error
	case .Warning: return .Warning
	case .Info: return .Info
	case .Ignore:
	}
	return .Hint
}

marker_severity_to_severity :: proc(severity: Marker_Severity) -> base.Severity {
	switch severity {
	case .Error: return .Error
	case .Warning: return .Warning
	case .Info: return .Info
	case .Hint:
	}
	return .Ignore
}

// 1-based line and column numbers in UTF-16 units.
Related_Information :: struct {
	resource:          base.Uri,
	message:           string,
	start_line_number: int,
	start_column:      int,
	end_line_number:   int,
	end_column:        int,
}

Marker_Code :: struct {
	value:  string, // "" when absent
	target: Maybe(base.Uri),
}

Marker_Data :: struct {
	code:                Marker_Code,
	severity:            Marker_Severity,
	message:             string,
	source:              string, // "" when absent
	start_line_number:   int,
	start_column:        int,
	end_line_number:     int,
	end_column:          int,
	model_version_id:    Maybe(int),
	related_information: []Related_Information,
	tags:                []Marker_Tag,
	origin:              string,
}

Resource_Marker :: struct {
	resource: base.Uri,
	marker:   Marker_Data,
}

Marker :: struct {
	owner:      string,
	resource:   base.Uri,
	using data: Marker_Data,
	serial:     u64, // of the change that brought it: equal markers of a later change are other ones
}

Marker_Statistics :: struct {
	errors:   int,
	warnings: int,
	infos:    int,
	unknowns: int,
}

Marker_Read_Options :: struct {
	owner:                   string, // "": every owner
	resource:                Maybe(base.Uri),
	severities:              Maybe(int), // Marker_Severity values or-ed together
	take:                    int, // 0: all
	ignore_resource_filters: bool,
}

// Copies everything the marker data points to.
marker_data_clone :: proc(m: Marker_Data, allocator := context.allocator) -> Marker_Data {
	out := m
	out.code.value = strings.clone(m.code.value, allocator)
	if target, ok := m.code.target.?; ok do out.code.target = base.uri_clone(target, allocator)
	out.message = strings.clone(m.message, allocator)
	out.source = strings.clone(m.source, allocator)
	out.origin = strings.clone(m.origin, allocator)
	out.related_information = make([]Related_Information, len(m.related_information), allocator)
	for info, i in m.related_information {
		out.related_information[i] = info
		out.related_information[i].resource = base.uri_clone(info.resource, allocator)
		out.related_information[i].message = strings.clone(info.message, allocator)
	}
	out.tags = make([]Marker_Tag, len(m.tags), allocator)
	copy(out.tags, m.tags)
	return out
}

marker_data_destroy :: proc(m: Marker_Data, allocator := context.allocator) {
	delete(m.code.value, allocator)
	if target, ok := m.code.target.?; ok do base.uri_destroy(target, allocator)
	delete(m.message, allocator)
	delete(m.source, allocator)
	delete(m.origin, allocator)
	for info in m.related_information {
		base.uri_destroy(info.resource, allocator)
		delete(info.message, allocator)
	}
	delete(m.related_information, allocator)
	delete(m.tags, allocator)
}

// Owned by the caller.
marker_data_make_key :: proc(m: Marker_Data, allocator := context.allocator) -> string {
	return marker_data_make_key_optional_message(m, true, allocator)
}

// The message is optional to work around https://github.com/microsoft/vscode/issues/77475
marker_data_make_key_optional_message :: proc(m: Marker_Data, use_message: bool, allocator := context.allocator) -> string {
	SEPARATOR :: "¦"
	// Like upstream only the first separator is escaped.
	part :: proc(b: ^strings.Builder, value: string) {
		i := strings.index(value, SEPARATOR)
		if i < 0 {
			strings.write_string(b, value)
		} else {
			strings.write_string(b, value[:i])
			strings.write_string(b, "\\")
			strings.write_string(b, value[i:])
		}
		strings.write_string(b, SEPARATOR)
	}
	b := strings.builder_make(allocator)
	strings.write_string(&b, SEPARATOR)
	part(&b, m.source)
	part(&b, m.code.value)
	part(&b, marker_severity_to_string(m.severity))
	part(&b, m.message if use_message else "")
	fmt.sbprintf(&b, "%d¦%d¦%d¦%d¦", m.start_line_number, m.start_column, m.end_line_number, m.end_column)
	return strings.to_string(b)
}

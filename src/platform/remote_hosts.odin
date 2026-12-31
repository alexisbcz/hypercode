// Ported from vscode/src/vs/platform/remote/common/remoteHosts.ts (MIT)
package platform

import "core:strconv"
import "core:strings"
import "hc:base"

// "" when the uri is not remote. All results are slices of the arguments.
get_remote_authority :: proc(uri: base.Uri) -> string {
	return uri.authority if uri.scheme == base.SCHEMAS_VSCODE_REMOTE else ""
}

get_remote_name :: proc(authority: string) -> string {
	pos := strings.index_byte(authority, '+')
	return authority if pos < 0 else authority[:pos] // e.g. localhost:8000
}

get_remote_server_root_path :: proc(authority: string) -> string {
	pos := strings.index_byte(authority, '+')
	return "" if pos < 0 else authority[pos + 1:]
}

// ok is false when there is no port.
parse_authority_with_port :: proc(authority: string) -> (host: string, port: int, ok: bool) {
	return parse_authority(authority)
}

parse_authority_with_optional_port :: proc(authority: string, default_port: int) -> (host: string, port: int) {
	found: bool
	host, port, found = parse_authority(authority)
	if !found do port = default_port
	return
}

@(private = "file")
is_ipv6 :: proc(s: string) -> bool {
	if len(s) < 3 || s[0] != '[' || s[len(s) - 1] != ']' do return false
	for c in transmute([]u8)s[1:len(s) - 1] do switch c {
	case '0' ..= '9', 'a' ..= 'z', ':':
	case: return false
	}
	return true
}

@(private = "file")
parse_authority :: proc(authority: string) -> (host: string, port: int, has_port: bool) {
	if is_ipv6(authority) do return authority, 0, false // without a port
	colon := strings.last_index_byte(authority, ':')
	if colon < 0 || colon + 1 == len(authority) do return authority, 0, false
	for c in transmute([]u8)authority[colon + 1:] do if c < '0' || c > '9' do return authority, 0, false
	number, _ := strconv.parse_int(authority[colon + 1:], 10)
	return authority[:colon], number, true
}

is_loopback_host :: proc(host: string) -> bool {
	lower := strings.to_lower(host, context.temp_allocator)
	switch lower {
	case "localhost", "127.0.0.1", "::1", "[::1]", "0000:0000:0000:0000:0000:0000:0000:0001", "[0000:0000:0000:0000:0000:0000:0000:0001]":
		return true
	}
	return false
}

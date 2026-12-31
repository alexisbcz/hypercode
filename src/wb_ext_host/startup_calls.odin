// Actors of the next wave that the host calls at every start, before any extension runs. They accept these calls, so that the log only has
// errors that matter; everything else of them is answered with "not supported" by ext_host. See docs/gaps/wb_ext_host.md.
package wb_ext_host

import x "hc:ext_host"

@(private = "file")
nothing :: proc(_: rawptr, _: ^x.Call) {}

@(private = "file")
no_tools :: proc(_: rawptr, call: ^x.Call) {x.call_reply(call, x.rpc_json(x.js_array()))}

@(private = "file", rodata)
terminal_methods := [?]x.Method{{"$registerProcessSupport", nothing}}
@(private = "file", rodata)
task_methods := [?]x.Method{{"$registerSupportedExecutions", nothing}, {"$registerTaskSystem", nothing}}
@(private = "file", rodata)
debug_methods := [?]x.Method{{"$registerDebugTypes", nothing}}
@(private = "file", rodata)
tools_methods := [?]x.Method{{"$getTools", no_tools}}

@(private)
startup_calls_connect :: proc(rpc: ^x.Rpc) {
	x.rpc_set(rpc, .Main_Terminal_Service, nil, terminal_methods[:])
	x.rpc_set(rpc, .Main_Task, nil, task_methods[:])
	x.rpc_set(rpc, .Main_Debug_Service, nil, debug_methods[:])
	x.rpc_set(rpc, .Main_Language_Model_Tools, nil, tools_methods[:])
}

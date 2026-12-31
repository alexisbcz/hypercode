// Ported from vscode/src/vs/platform/workspace/common/workspaceTrust.ts (MIT)
package platform

import "hc:base"

Workspace_Trust_Request_Button_Type :: enum u8 {
	Continue_With_Trust,
	Continue_Without_Trust,
	Manage,
	Cancel,
}

Workspace_Trust_Request_Button :: struct {
	label: string,
	type:  Workspace_Trust_Request_Button_Type,
}

Resource_Trust_Request_Options :: struct {
	uri:               base.Uri,
	uris:              []base.Uri,
	workspace_file:    Maybe(base.Uri),
	message:           string,
	plural_message:    string,
	remote_host_label: string,
}

Workspace_Trust_Request_Options :: struct {
	buttons: []Workspace_Trust_Request_Button,
	message: string,
}

// Interfaces, implemented by the application. Arguments are borrowed for the call; returned promises are references.
Workspace_Trust_Enablement_Service :: struct {
	data:                       rawptr,
	is_workspace_trust_enabled: proc(data: rawptr) -> bool,
}

Workspace_Trust_Authority_Mapping :: struct {
	scheme:                       string,
	authority:                    string,
	target_scheme:                string,
	target_authority:             string,
	alternate_target_authorities: []string,
}

Workspace_Trust_Uri_Info :: struct {
	uri:     base.Uri,
	trusted: bool,
}

Workspace_Trust_Info :: struct {
	uri_trust_info: []Workspace_Trust_Uri_Info,
}

Workspace_Trust_Transition_Participant :: struct {
	data:        rawptr,
	participate: proc(data: rawptr, trusted: bool) -> ^base.Promise(struct{}),
}

Workspace_Trust_Management_Service :: struct {
	data:                                      rawptr,
	on_did_change_trust:                       base.Emitter(bool),
	on_did_change_trusted_folders:             base.Emitter(struct{}),
	workspace_resolved:                        ^base.Promise(struct{}),
	workspace_trust_initialized:               ^base.Promise(struct{}),
	accepts_out_of_workspace_files:            bool,
	is_workspace_trusted:                      proc(data: rawptr) -> bool,
	is_workspace_trust_forced:                 proc(data: rawptr) -> bool,
	can_set_parent_folder_trust:               proc(data: rawptr) -> bool,
	set_parent_folder_trust:                   proc(data: rawptr, trusted: bool) -> ^base.Promise(struct{}),
	can_set_workspace_trust:                   proc(data: rawptr) -> bool,
	set_workspace_trust:                       proc(data: rawptr, trusted: bool) -> ^base.Promise(struct{}),
	is_workspace_trust_source_resolved:        proc(data: rawptr) -> bool,
	resolve_workspace_trust:                   proc(data: rawptr) -> ^base.Promise(struct{}),
	get_uri_trust_info:                        proc(data: rawptr, uri: base.Uri) -> ^base.Promise(Workspace_Trust_Uri_Info),
	set_uris_trust:                            proc(data: rawptr, uris: []base.Uri, trusted: bool) -> ^base.Promise(struct{}),
	register_trusted_authority:                proc(data: rawptr, scheme, authority: string) -> base.Disposable,
	register_trust_authority_mapping:          proc(data: rawptr, mapping: Workspace_Trust_Authority_Mapping) -> base.Disposable,
	get_trusted_uris:                          proc(data: rawptr, allocator := context.allocator) -> []base.Uri,
	set_trusted_uris:                          proc(data: rawptr, uris: []base.Uri) -> ^base.Promise(struct{}),
	add_workspace_trust_transition_participant: proc(data: rawptr, participant: Workspace_Trust_Transition_Participant) -> base.Disposable,
}

Workspace_Trust_Uri_Response :: enum u8 {
	Open = 1,
	Open_In_New_Window = 2,
	Cancel = 3,
}

// The results of the request procedures are nil when the request was cancelled.
Workspace_Trust_Request_Service :: struct {
	data:                                                rawptr,
	on_did_initiate_open_files_trust_request:            base.Emitter(struct{}),
	on_did_initiate_workspace_trust_request:             base.Emitter(Maybe(Workspace_Trust_Request_Options)),
	on_did_initiate_workspace_trust_request_on_startup:  base.Emitter(struct{}),
	on_did_initiate_resources_trust_request:             base.Emitter(Resource_Trust_Request_Options),
	complete_open_files_trust_request:                   proc(data: rawptr, result: Workspace_Trust_Uri_Response, save_response: bool) -> ^base.Promise(struct{}),
	request_open_files_trust:                            proc(data: rawptr, open_files: []base.Uri) -> ^base.Promise(Workspace_Trust_Uri_Response),
	complete_resources_trust_request:                    proc(data: rawptr, uri: base.Uri, result: Workspace_Trust_Uri_Response) -> ^base.Promise(struct{}),
	request_resources_trust:                             proc(data: rawptr, options: Resource_Trust_Request_Options) -> ^base.Promise(Maybe(bool)),
	cancel_workspace_trust_request:                      proc(data: rawptr),
	complete_workspace_trust_request:                    proc(data: rawptr, trusted: Maybe(bool)) -> ^base.Promise(struct{}),
	request_workspace_trust:                             proc(data: rawptr, options: Maybe(Workspace_Trust_Request_Options)) -> ^base.Promise(Maybe(bool)),
	request_workspace_trust_on_startup:                  proc(data: rawptr),
}

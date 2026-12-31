// Ported from vscode/src/vs/editor/common/editorFeatures.ts (MIT)
package editor_common

import "base:runtime"
import "hc:base"
import "hc:platform"

// A feature that exists once, not once per editor. Created when the first editor is,
// disposed with the Code_Editor_Service.
Editor_Feature :: struct {
	create: proc(services: ^platform.Services) -> base.Disposable,
}

@(private = "file")
features: [dynamic]Editor_Feature

register_editor_feature :: proc(create: proc(services: ^platform.Services) -> base.Disposable) {
	if features.allocator.procedure == nil do features.allocator = runtime.heap_allocator()
	append(&features, Editor_Feature{create})
}

// Borrowed until the next registration.
get_editor_features :: proc() -> []Editor_Feature {return features[:]}

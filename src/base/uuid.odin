// Ported from vscode/src/vs/base/common/uuid.ts (MIT)
package base

import "core:crypto"
import "core:encoding/uuid"
import "core:strings"

// A random (version 4) UUID in lower case. Owned by the caller.
generate_uuid :: proc(allocator := context.allocator) -> string {
	context.random_generator = crypto.random_generator()
	return uuid.to_string(uuid.generate_v4(), allocator)
}

// Namespace should be 3 letters, e.g. `abc-<uuid>`. Owned by the caller.
prefixed_uuid :: proc(namespace: string, allocator := context.allocator) -> string {
	return strings.concatenate({namespace, "-", generate_uuid(context.temp_allocator)}, allocator)
}

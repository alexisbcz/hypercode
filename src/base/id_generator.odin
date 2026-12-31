// Ported from vscode/src/vs/base/common/idGenerator.ts (MIT)
package base

import "core:fmt"

Id_Generator :: struct {
	prefix:  string,
	last_id: int,
}

default_generator := Id_Generator{prefix = "id#"}

id_generator_next_id :: proc(g: ^Id_Generator, allocator := context.allocator) -> string {
	g.last_id += 1
	return fmt.aprintf("%s%d", g.prefix, g.last_id, allocator = allocator)
}

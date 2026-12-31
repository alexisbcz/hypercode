// Written for Hypercode.
// The integrated terminal and tasks. The application calls register_terminal once, before the first window opens.
package wb_terminal

import "hc:base"
import wb "hc:workbench"

register_terminal :: proc() {
	register_context_keys()
	register_terminal_settings()
	register_task_settings()
	register_panel()
	register_terminal_editor()
	register_service()
	register_terminal_actions()
	register_task_actions()
	register_terminal_quick_access()
	wb.register_disposable(base.to_disposable(nil, proc(_: rawptr) {builtin_matchers_shutdown()}))
}

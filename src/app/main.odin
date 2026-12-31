// Hypercode: the program. It joins the feature packages and hands over to the workbench.
package app

import "core:os"
import _ "hc:diffs" // first: the compiler then checks its types in an order that works
@(require) import "hc:base"
@(require) import "hc:wb_scm"
import wb "hc:workbench"

main :: proc() {
	when ODIN_OS == .Windows {
		base.win_crash_report_install() // only in debug builds
		base.win_read_arguments()
		// git and ssh start this program to ask for a password
		if is_helper, exit_code := wb_scm.askpass_run_as_helper(); is_helper do os.exit(exit_code)
	}
	// False when another Hypercode took over the files of the command line, or without a graphical session
	_ = wb.application_run({arguments = os.args[1:], register = register_features})
}

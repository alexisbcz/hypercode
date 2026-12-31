// Hypercode: the program. It joins the feature packages and hands over to the workbench.
package app

import "core:os"
import _ "hc:diffs" // first: the compiler then checks its types in an order that works
import wb "hc:workbench"

main :: proc() {
	// False when another Hypercode took over the files of the command line, or without a graphical session
	_ = wb.application_run({arguments = os.args[1:], register = register_features})
}

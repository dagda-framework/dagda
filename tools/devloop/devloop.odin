// Package devloop holds `dagda new` and `dagda dev` (#152). This is the
// placeholder the CLI dispatches to until the #152 change replaces it.
package devloop

import "core:fmt"

cmd_new :: proc(args: []string) -> int {
	fmt.eprintln("dagda new: not available in this build (#152)")
	return 2
}

cmd_dev :: proc(args: []string) -> int {
	fmt.eprintln("dagda dev: not available in this build (#152)")
	return 2
}

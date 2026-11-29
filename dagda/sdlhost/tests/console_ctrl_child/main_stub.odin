#+build !windows
package main

import "core:fmt"
import "core:os"

main :: proc() {
	fmt.eprintln("console-ctrl-child is a Windows-only regression fixture")
	os.exit(2)
}

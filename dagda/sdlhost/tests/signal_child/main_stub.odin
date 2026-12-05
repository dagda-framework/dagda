#+build windows
package main

import "core:fmt"
import "core:os"

main :: proc() {
	fmt.eprintln("signal-child is a POSIX-only regression fixture")
	os.exit(2)
}

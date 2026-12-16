#+build !darwin
#+build !windows
package sdlhost

import "core:os"
import "core:strings"

platform_languages :: proc() -> []string {
	for name in ([?]string{"LC_ALL", "LC_MESSAGES", "LANG"}) {
		value := os.get_env(name, context.temp_allocator)
		if value != "" { return strings.split(value, ":", context.temp_allocator) }
	}
	return nil
}

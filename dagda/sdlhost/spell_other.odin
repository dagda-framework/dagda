#+build !linux
#+build !darwin
#+build !windows
package sdlhost

import "dagda:dagda"

// No platform spelling checker on this platform: the host uses the bundled
// fallback when the app supplies one (#158, docs/spelling.md).
spell_platform_open :: proc(language: string) -> (checker: dagda.Spell_Checker, ok: bool) {
	return {}, false
}

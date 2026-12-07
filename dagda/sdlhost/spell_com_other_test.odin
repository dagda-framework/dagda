#+build !windows
package sdlhost

// Only Windows providers initialise COM.
spell_com_balanced :: proc() -> bool {
	return true
}

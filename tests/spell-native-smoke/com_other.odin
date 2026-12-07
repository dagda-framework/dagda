#+build !windows
package main

// Only the Windows provider initialises COM.
com_balanced :: proc() -> bool { return true }

// Nothing to pump: Enchant and NSSpellChecker answer synchronously.
pump_messages :: proc() {}

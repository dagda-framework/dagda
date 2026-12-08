# Modifier select

Shift+click and Ctrl+click on editable canvas text boxes (issue #259). See [docs/modifier-clicks.md](../../docs/modifier-clicks.md) for the contract.

- **Canvas:** a title and a body text box, both editable with edge bands and handles, and a shape.
- **Plain press:** inside a box, places the caret and edits text, as before.
- **Shift+press and Ctrl+press (Cmd+press too):** inside a box, claimed through `App.claim_modified_press`. The box toggles in the selection, which is drawn as a frame and shown in the status line, and text editing ends. Alt+press is declined, so it keeps the default.
- **Toolbar:** "Claim" turns the hook off, which restores the default: Shift+press extends the text selection.

The acceptance test drives the window over `--control-stdin` and a separate `dagda-client` over `--socket`. It covers:
- the claim during an IME composition, which is cancelled and never committed;
- Ctrl toggling;
- Alt being declined;
- queued plain, modified and plain presses;
- a Shift drag on an edge handle and a Ctrl press on a border band;
- plain drag text selection;
- driver clicks with modifiers, malformed ones refused with nothing queued;
- a driver Ctrl+click while the operator holds Ctrl;
- opting out.

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/modifier-select/tests/e2e_modifier_select.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/modifier-select/tests/e2e_modifier_select.py
```

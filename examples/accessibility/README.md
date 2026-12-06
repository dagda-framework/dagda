# Accessibility Example (`examples/accessibility`)

Demonstrates Dagda's platform-neutral accessibility semantics (`sdlhost.Accessibility_Node`,
`Resolved_A11y_Node`) and the Linux AT-SPI2 D-Bus adapter.

## What this fixture exposes

- **Heading** (level 1, `canvas.heading`, `"Accessibility Demo"`)
- **Editable multiline paragraph** (`canvas.body`, `"Document body"`, initial `"Hello café"`)
- **Single-line editable text field** (`canvas.title`, `"Document title"`, initial `"Draft"`)
- **Push button** (`canvas.submit`, `"Submit"`)
- **Toggle button** (`toolbar.bold`, `"Bold"`, bound in `App.toggle_buttons`)
- **Menu bar** (`File` with enabled `New` and disabled `Save`; `View` with checkable `Word Wrap`)

App driver roles (`canvas.heading`, `canvas.body`, `toolbar.bold`, etc.) remain
unchanged in `--socket` `inspect`.

## Linux AT-SPI2 Runtime & Fallback

- The Linux adapter loads `libdbus-1.so.3` at runtime via `core:dynlib` (no
  extra compile-time `-dev` headers).
- Respects `NO_AT_BRIDGE=1` and gracefully falls back if the AT-SPI2 bus is
  unavailable, never blocking startup or driver socket readiness.

## Running Scripted AT-SPI2 CI Inspection

```bash
python3 examples/accessibility/tests/acceptance_test.py
```

This runs fallback checks plus an isolated `dbus-run-session` + `at-spi2-registryd`
tree inspection and interaction check on both `SDL_VIDEODRIVER=dummy` and
`SDL_VIDEODRIVER=offscreen`.

## Real Screen-Reader Verification (Orca)

Scripted AT-SPI2 inspection verifies the D-Bus tree, interfaces, and actions,
but is **not** a substitute for a real screen reader. Real desktop verification
runs Orca 51.1 against a built `examples/accessibility` binary on an isolated
X11 display and private AT-SPI2 bus (never modifying the user's live desktop).

## Cross-Platform Status (#150)

This foundation PR ships the shared semantics (`dagda/sdlhost/a11y.odin`), host
lifecycle hooks, Linux AT-SPI2 adapter (`dagda/sdlhost/a11y_linux.odin`),
runnable fixture, and CI tree inspection. Dedicated macOS NSAccessibility
(VoiceOver) and Windows UI Automation (NVDA) adapters are implemented in
separate PRs targeting this shared contract before closing `#150`.

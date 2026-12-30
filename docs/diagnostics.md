# Driver Diagnostics and Preferences (`logs`, `perf`, `prefer`)

Issue #169 adds three driver commands so an agent or test harness can read recent app/host logs, inspect per-phase frame timings with changed-element attribution on every desktop host, and override runtime appearance and accessibility preferences without restarting the app.

## Commands

With `dagda-client` (or `dagda` against a `--driver` app):

```sh
# Read recent app (core:log) and host log lines incrementally
dagda-client "$SOCK" logs
dagda-client "$SOCK" logs --cursor 4 --level warning --limit 50

# Read per-phase frame timings (us) and changed elements for recent frames
dagda-client "$SOCK" perf
dagda-client "$SOCK" perf --limit 5

# Override appearance, text scale, reduced motion, high contrast, and locale live
dagda-client "$SOCK" prefer --appearance light --text-scale 1.25 --reduced-motion on --high-contrast on --locale fr-FR
dagda-client "$SOCK" prefer --appearance dark
dagda-client "$SOCK" prefer --reset
dagda-client "$SOCK" appearance
```

In multi-window apps, `dagda-client "$SOCK" --window <id> ...` (or `"window": <id>` in raw JSON) routes `prefer`, `perf`, and window-scoped `logs` to that specific window.

## Permissions

When driver authentication (`driver.Policy`) is enabled:
- `logs` and `perf` require `Scope.Trace`.
- `prefer` is a mutating host op and requires `Scope.Invoke` (while read-only `appearance` requires `Scope.Inspect`).

## Details

- **`logs`**: Fixed-capacity ring buffer (`LOG_BUFFER_CAPACITY = 256`, `LOG_ENTRY_MAX_BYTES = 1024`) with monotonic 1-based `cursor`, `dropped` count, and `truncated` flag when a requested cursor predates the oldest retained line. `sdlhost.run` and `sdlhost.run_multi` wrap `context.logger` automatically so standard `core:log` calls are captured and still forwarded to any existing logger.
- **`perf`**: Cross-platform `SDL_GetTicksNS()` timing of `build_us`, `layout_us`, `resolve_us`, `draw_us`, `present_us`, and `total_us` per window in a bounded 64-frame ring buffer, attributing each rebuild to changed elements (`added`, `removed`, `text`, `bounds`, `kind`), distinguishing scroll-moved frames (`scroll_moved`) from full rebuilds and paint-only frames, and reporting [dirty-region partial repaint](dirty-regions.md) tile and pixel counts (`damage_full`, `dirty_tiles`, `total_tiles`, `repainted_pixels`, `total_pixels`). Works identically on Linux, macOS, and Windows. Used by the [CI performance budgets gate](perf-budgets.md).
- **`prefer`**: Reuses the v0.8.0 `System_Appearance` pipeline (adding `locale`), validates all fields atomically before mutating state, triggers `App.on_appearance`, and rebuilds/presents in-place while preserving app state and keyboard focus.

The initial locale comes from SDL platform preferences or `DAGDA_LOCALE`. Apps can filter supported tags with `App.supports_locale`. A rejected locale returns `Unsupported_Locale` before any preference changes. A successful `prefer --locale TAG` updates the locale returned by `appearance` and delivered to `App.on_appearance`. Use `prefer --reset` to restore the startup preferences, including subsequent platform locale changes. See [Localisation](localisation.md).

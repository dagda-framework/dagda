# Driven Host Clock and App Timers

Issue #164 adds a **driven clock** mode (`--driven-clock` / `Run_Options.driven_clock`) and a host-thread app timer API so driver scripts and e2e tests can advance host time deterministically without wall-clock sleeps or polling loops.

## Normal vs. Driven Mode

- **Normal production runs** (`driven_clock = false`, the default) are unchanged: every host time source and app timer reads monotonic wall time (`SDL_GetTicks()`), and `clock-advance` / `clock-settle` return `Clock_Not_Driven`.
- **Driven runs** (`--clock driven` or `--driven-clock`) start host time at `0 ms` and advance it **only** when the driver issues `clock +<ms>` (`clock-advance`) or `clock settle` (`clock-settle`).

Every host time source reads the same host clock:
- caret blink (`caret_blink_tick`)
- tooltip hover/focus delay (`tooltip_update`)
- keymap sequence timeouts and user keymap reload polls (`keymap_tick`, `keymap_poll_user`)
- element transitions (`transition_advance`)
- scroll physics, overscroll spring-back, and overlay scroll bar fades (`scroll_tick`)
- animated images (`image_anim_tick` — WebP, GIF, APNG)
- periodic system appearance polls (`appearance_poll_periodic`)
- app timers (`sdlhost.set_timer`, `sdlhost.set_interval`, `sdlhost.cancel_timer`, `sdlhost.host_now_ms`)

## Driver and CLI Commands

With `dagda-client` or `dagda`:

```sh
# Query current host clock and pending finite work
dagda-client "$SOCK" clock now
dagda clock now

# Advance driven host time by N milliseconds (steps all due timers/transitions in order)
dagda-client "$SOCK" clock +600
dagda clock +600

# Advance until no finite host/app work remains (bounded by max_ms and max_steps)
dagda-client "$SOCK" clock settle
dagda clock settle
```

In multi-window apps, `dagda-client "$SOCK" --window <id> clock ...` (or the raw wire `"window": <id>` field) targets a specific window's clock independently.

### Bounded `clock settle`

`clock settle` advances chronologically through all finite pending work:
- one-shot app timers (`set_timer`)
- pending tooltip delays
- pending keymap sequence timeouts
- active element transitions
- active scroll animations (eased wheel steps, momentum coasts, overscroll springs, and overlay scroll bar holds/fades)

Repeating work (caret blink, `set_interval`, periodic keymap polls) still fires as time passes during `advance` or `settle`, but does not prevent `settle` from completing once finite work is done. `settle` is strictly bounded (`max_ms` default `10000`, cap `60000`; `max_steps` default `500`, cap `2000`): an unbounded chain of self-rescheduling one-shot timers stops cleanly with `"settled": false, "capped": true`.

## Testing a Transition Frame by Frame

With the clock driven, a test can capture an animation at exact timestamps and
interrupt it between two of them. [`examples/spring-switch`](../examples/spring-switch/)
moves a switch knob 16 logical pixels on a position spring, with a solid square
marker riding on the knob. Its test
([`tests/e2e_spring_switch.py`](../examples/spring-switch/tests/e2e_spring_switch.py))
advances the clock in 16 ms steps, captures each frame and reads the knob's
painted position from the marker's fully covered pixels. It toggles the switch
back while the knob is halfway out, checks that the clock still reads the same
time and that the knob is painted where it was, and follows the return until the
knob settles at its origin. A second run from a fresh process must produce the
same positions and byte-identical captures. The test also runs two broken builds
of the app, one with no transition and one that jumps home when toggled off, and
requires both to fail.

The pattern is:

```sh
dagda-client "$SOCK" invoke 1 activate        # change the target; the clock does not move
dagda-client "$SOCK" clock +16                # step the transition by exactly 16 ms
dagda-client "$SOCK" capture --out frame.png  # the frame at that timestamp
dagda-client "$SOCK" clock settle             # run the transition to rest
```

Make sure reduced motion is off for the run (the example sets
`App.reduced_motion = .Off`, which takes precedence over `DAGDA_REDUCED_MOTION`
and the system setting); otherwise every transition snaps to its target.

## Host Time vs. External Compositor & I/O Completion

The driven clock controls **host-internal time only**. External asynchronous work—socket I/O, `control_stdin`, background worker threads (`request_rebuild`), and desktop compositor transitions such as `request_fullscreen`—still completes on real OS/compositor scheduling:
- The host event loop keeps bounded `SDL_WaitEventTimeout` waits so socket, stdin, and compositor events are serviced promptly in driven mode.
- Advancing or settling the driven clock never fabricates external compositor events (such as `WINDOW_ENTER_FULLSCREEN` / `WINDOW_LEAVE_FULLSCREEN`). Tests waiting on external compositor completion or worker threads should still wait for the resulting event/state with a bounded wall-time timeout.

## App Timer API (`dagda/sdlhost`)

Called on the host thread during an app callback:

```odin
id := sdlhost.set_timer(250, my_callback, &app)
rep := sdlhost.set_interval(1000, my_tick, &app)
sdlhost.cancel_timer(id)
now := sdlhost.host_now_ms()
```

When a timer callback returns `true`, the host rebuilds and redraws the window. `set_timer` and `set_interval` return `0` (leaving existing timers unchanged) if called outside a host callback, if `cb == nil`, if `now + delay` would overflow `u64`, or if timer storage allocation fails.

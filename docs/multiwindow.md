# Multi-window apps

`sdlhost.run_multi` hosts an app that opens more than one window, such as a
slide editor with a presenter view beside it. Each window is an ordinary
`App` opened with `open_window` from `Multi_App.on_start` (or later, from any
host-thread callback). Each window has its own focus, selection, IME
composition, menus, popups and rebuild handle. One driver socket serves every
window.

```odin
sdlhost.run_multi({
	user_data = &state,
	on_start  = proc(data: rawptr, session: ^sdlhost.Window_Session) -> bool {
		s := (^State)(data)
		_, _, ok := sdlhost.open_window(session, editor_app(s))
		return ok
	},
}, opts)
```

[`examples/multiwindow`](../examples/multiwindow/main.odin) opens two
documents. [`examples/runner-parity`](../examples/runner-parity/main.odin)
runs one app under either runner.

## Reaching a window

Windows are numbered from 1 in the order they open. `{"op":"windows"}` lists
them and names the active one. Every other driver request may carry
`"window": N`. It then reads or changes window N without moving the person's
focus. Without it, the request goes to the active window, the last one
focused or clicked. `dagda-client SOCK --window N ...` adds the field.

`--control-stdin` lines go to the active window. Three lines are answered for
the whole app:

| Line | Effect |
| --- | --- |
| `focus-window N` | Makes window N active, so the following lines reach it. |
| `close-window N` | Asks window N to close, as its close button would (`on_close_request` runs). |
| `quit` | Ends `run_multi`. |

## Same tooling as `run`

An app that moves from `sdlhost.run` to `sdlhost.run_multi` keeps its tests
(#296). `run_multi` accepts every `Run_Options` field that `run` does, from
the same `parse_cli_args`, and behaves the same way.

| Option | Under `run_multi` |
| --- | --- |
| `--socket`, `--driver`, `--auth-token-file` | One socket for every window. |
| `--control-stdin` | Each line reaches the active window byte for byte, apart from its line ending, as under `run`: `text ten ` keeps its trailing space and `text  ` types one space. |
| `--size WxH` | Sizes the first window, as `run` sizes its only one. Later windows use their `App.width` and `height`. |
| `--snap`, `--tree`, `--final-frame` | Taken from the first window, or from the window `--window N` names. All the windows `on_start` opens are built first. An unknown window exits 1. |
| `--script` | Steps act on the active window, or on the window a step names with `"window": N` (see [scripts.md](scripts.md#steps-in-a-multi-window-app)). |
| `--trace` | One trace for every window. Each record made while a window is dispatched carries `"window": N`. |
| `--virtual-time`, `--reduced-motion`, `--driven-clock` | Apply to every window. |

Every driver op `run` registers is registered once under `run_multi` and
answered by the targeted window. That includes `palette` and `palette-set`,
the dialog, scroll, clock, keymap, focus, selection, appearance, hint and
diagnostics ops, and the inspector's ops in inspector builds. Both runners
take the list from one place, `host_register_window_ops`, so an op added
there reaches both. `windows`, `tree` and `capture` are registered by each
runner itself.

Under `run` the one window is window 1. `--window 1` and `"window": 1` are
accepted there; any other ID is refused.

### Checking parity

[`examples/runner-parity/tests/e2e_runner_parity.py`](../examples/runner-parity/tests/e2e_runner_parity.py)
runs the same app under both runners and compares the results:

- The same control lines leave the same text.
- Every op gives the same outcome.
- `--snap`, `--tree` and `--final-frame` write byte-identical files.
- One script passes under both runners, and their traces match record for
  record once times, frame serials and window IDs are dropped.

It also opens a second window with the same element IDs and checks that a
request, a control line or a script step aimed at window 2 leaves window 1
alone.

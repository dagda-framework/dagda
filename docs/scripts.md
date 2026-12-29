# Input scripts and run traces

Any Dagda app built on `sdlhost.run` or `sdlhost.run_multi` and
`sdlhost.parse_cli_args` can write a
trace of what happened in a run, and can play a JSON script:

```sh
# Any session: real input, --control-stdin lines, driver socket requests.
build/box-edit --socket /tmp/box.sock --control-stdin --trace build/live.jsonl
# A scripted run (the trace is optional).
build/counter --script examples/counter/tests/scripts/counter.json --trace build/counter.jsonl
```

`--trace` works with or without `--script`, but not with the headless
`--snap`/`--tree` runs.

The window opens as usual (set `SDL_VIDEODRIVER=dummy` for no display). The
host plays one step per pass of its event loop and exits **0** when every step
passed, **1** at the first failing step (later steps do not run), and **2**
when the script cannot be read. It needs no Python, no `--control-stdin`
parsing, and no polling loops in the test.

## A script

```json
{"steps": [
  {"expect": {"role": "counter.value", "text": "0"}},
  {"click": {"role": "counter.increment"}, "name": "click the button"},
  {"expect": {"role": "counter.value", "text": "1"}},
  {"invoke": {"role": "counter.increment"}, "name": "a driver invokes it"},
  {"key": "tab"},
  {"key": "space"},
  {"calls": [
    {"callback": "handle", "id": 2, "origin": "local"},
    {"callback": "handle", "id": 2, "origin": "driver"},
    {"callback": "handle", "id": 2, "origin": "local"}
  ]},
  {"snap": "build/counter.png"}
]}
```

A script is `{"steps": [...]}` (or the array alone). Each step is an object
with exactly one verb, plus an optional `"name"` that failures and the trace
repeat.

### Targets and conditions

Elements are found in the driver tree (`{"op":"tree"}`; see
[capture.md](capture.md)), so a selector can use anything `inspect` reports:
`id`, `role`, `text`, `toggle`, `checked`, `tooltip`, `drawn`, ... Every key
must match; objects match by subset, arrays element by element, numbers by
value. `"index": n` picks the n-th match (default the first).
`"drawn": {}` means "painted somewhere"; `"drawn": null` means "not painted"
(a closed menu's items).

A target with only `"x"` and `"y"` is a logical window point.

### Steps in a multi-window app

Under `sdlhost.run_multi` ([multiwindow.md](multiwindow.md)) a step acts on
the active window: its targets are found in that window's tree, and its input
is pushed to it. Give a step `"window": N` to act on window N instead,
whichever window is active:

```json
{"steps": [
  {"click": {"role": "pane.field"}, "window": 2},
  {"text": "notes", "window": 2},
  {"expect": {"role": "pane.field", "text": ""}, "window": 1},
  {"driver": {"op": "palette", "window": 1}, "reply": {"surface": "closed"}}
]}
```

A `driver` or `invoke` step goes to the step's window unless the request
itself names one, as a socket client's would. A step naming a window that is
not open fails (`window 7 is not open`). Under `run` the one window is 1;
`"window": 1` is accepted there, and any other ID fails the same way.

### Verbs

| Verb | Argument | What it does |
| --- | --- | --- |
| `click`, `right_click`, `move` | target | Injects pointer events at the centre of the element's `drawn` rectangle (or the point). |
| `key` | `"tab"`, `"enter"`, `"primary+z"`, ... | Injects a key down and up. `primary+` is Command on macOS and Ctrl elsewhere; `word+` and `paragraph+` are Option on macOS and Ctrl elsewhere (`paragraph+shift+down`). With Left, Right, Up, Down, Home, End, Backspace or Delete, any of `ctrl+`, `shift+`, `alt+` and `cmd+` combine (`ctrl+shift+end`). Other names are the `--control-stdin` key names. |
| `text` | string | Injects committed text input. |
| `preedit` | string | Injects an IME composition (uncommitted). |
| `invoke` | target, optional `"action"` | Sends `{"op":"invoke"}` for the element through the driver. |
| `driver` | a driver request object, optional `"timeout_ms"` | Sends any driver request (`preview`, `commit`, `edits`, `capture`, ...). With `"timeout_ms"`, sends it again (at most every 50 ms) until the reply matches, and fails at the timeout; only read-only requests (`dialog`, `tree`, `edits`, ...) may be repeated this way. |
| `wait` | condition, optional `"timeout_ms"` (3000) | Passes as soon as the condition holds; fails at the timeout. |
| `expect` | condition, or `{..., "missing": true}` | Passes only if the condition holds now. |
| `calls` | array of callback objects | The callbacks since the previous `calls` step, in order, each matching by subset; the count must be exact. |
| `snap`, `tree` | path | Writes a PNG of the window, or the tree JSON. A relative path is from the app's working directory; missing directories are created. |

`invoke` and `driver` steps expect a reply matching `{"ok":true}`; give
`"reply": {...}` to expect something else, for example
`{"ok": false, "error": "Unsupported_Action"}`.

### File dialogs

A script cannot answer a native Open or Save panel, so in a `--script` run
every window's file dialogs start in automated mode (as if the script had
sent `{"op":"dialog-mode","automated":true}` first): `show_open_dialog` and
`show_save_dialog` open no panel, even on a desktop, and the dialog waits
for a driver `dialog-answer`. A script can send `dialog-mode` with
`"automated": false` to turn that off. The driver ops are in
[examples/file-shortcuts/README.md](../examples/file-shortcuts/README.md);
a `.dtest` answers with `answer dialog` and `cancel dialog`, below.

### Local input and driver actions stay distinct

Input steps (`click`, `key`, `text`, ...) enter SDL's event queue exactly like
`--control-stdin` lines, so the host's focus, menus, IME and shortcuts all run
and an `Action_Handler` sees `current_action_origin() == .Local`. `invoke` and
`driver` steps take the driver socket's own path (`driver.server_dispatch_line`:
the same validation, routing and rebuild), so it sees `.Driver`. The trace
records both, below.

## Portable tests (`.dtest`)

A file ending in `.dtest` is a short test (#166) that the host compiles to the
steps above when it loads it, so it runs through the same runtime, with the
same flags, on Linux, macOS and Windows:

```sh
build/counter --script examples/counter/tests/portable/counter.dtest
```

```text
# A comment: '#' not followed by a digit.
test "a click adds one"
  expect text "counter.value" == "0"
  tap "counter.increment"
  expect text "counter.value" == "1"

test "a driver invoke reaches the same handler"
  invoke "counter.increment"
  expect text "counter.value" == "2"
```

**One app, one state.** A file runs in one app process, from top to bottom.
A `test "name"` line starts a named section; it does not restart the app or
reset anything, so each test starts from the state the previous one left
(the counter's second test expects `2` because the first clicked once). To
start from a fresh app, put the test in its own file. Indentation is for
reading only.

A **target** is a `"role"` or an object ID such as `#12`, optionally followed
by `with text "..."`: `tap "menu.title" with text "File"`. The first match
is used.

**Object IDs are matched exactly**, as integers over the whole `u64`
range, in `.dtest` and JSON scripts alike, and the trace records them
exactly (geometry stays fractional). That includes the IDs the host
generates for menu titles, which count down from 18446744073709551614. A
literal above 18446744073709551615 (or a JSON number below
-9223372036854775808) is refused when the script loads, exit 2.
`#id with text "..."` must match both, including in `preview`, `commit` and
`expect revision`.

| Step | Compiles to |
| --- | --- |
| `tap T`, `right-tap T`, `hover T` | `click`, `right_click`, `move` |
| `type "text"` / `type T "text"` | `text` / `click` T, then `text` |
| `key NAME [times N]` | `key`, N times (1 to 1000). Names are case-insensitive: `Enter`, `shift+Right`, `primary+z`, `word+shift+left` |
| `preedit "text"` | `preedit` |
| `invoke T [ACTION] [-> refused ERROR]` | `invoke` |
| `expect C` / `wait C [within N ms\|s]` | `expect` / `wait` |
| `expect revision T == N` | `driver` `{"op":"edits"}`, reply `{"ok":true,"revision":N}` |
| `preview T EDIT rev N "text" [-> refused ERROR]` | `driver` `{"op":"preview"}` with a text argument |
| `commit T EDIT rev N "text" [-> refused ERROR]` | `driver` `{"op":"commit"}` with a text argument |
| `expect dialog [open\|save]`, `expect no dialog` | `driver` `{"op":"dialog"}`, reply `{"ok":true,"pending":true}` (with `"kind"`) or `{"pending":false}` |
| `wait dialog [open\|save] [within N ms\|s]`, `wait no dialog [...]` | the same `driver` step with `"timeout_ms"` (3000 by default), sent again until it matches |
| `answer dialog "path" ["path" ...] [filter N] [-> refused ERROR]` | a `wait dialog`, then `driver` `{"op":"dialog-answer","paths":[...]}`, reply `{"ok":true,"status":"ok"}` |
| `answer dialog error "message" [-> refused ERROR]` | a `wait dialog`, then `dialog-answer` with `"error"`, reply status `error` |
| `cancel dialog [-> refused ERROR]` | a `wait dialog`, then `dialog-answer` with `"cancel":true`, reply status `cancelled` |
| `capture "path"`, `dump "path"` | `snap`, `tree` |

A condition C is `text T == "..."`, `T` (it exists), `tree has T`,
`tree missing T` (no such element), `shown T` (painted) or `hidden T` (in
the tree, not painted: a closed menu's items). Driver requests given a role
target are sent with the ID that role resolves to when the step runs.

**File dialogs** (#520). A step that opens an Open or Save dialog is local
input (`key primary+o`, `tap "cmd.save_as"`); the answer is a driver
request, as a socket client's would be, so the app's `File_Dialog_Callback`
runs with the `dialog-answer` as its cause. A `.dtest` runs with file
dialogs in automated mode (above), so no native panel opens:

```text
test "Save As asks where to save"
  key primary+shift+s
  expect dialog save
  answer dialog "/tmp/saved.txt"
  expect text "doc.status" == "new=0 open=0 save=0 save_as=1 | save:ok"

test "backing out saves nothing"
  key primary+shift+s
  cancel dialog
  expect no dialog
```

`answer dialog` and `cancel dialog` first wait up to 3 s for a dialog to be
pending (each is two steps, named by the same line); for a dialog that takes
longer, put `wait dialog within 10 s` before it. With none pending, the step
fails at the timeout:

```text
test no-dialog.dtest:3 failed (test "Save asks nothing", step 2): answer dialog "out.txt"
  timed out after 3000 ms: expected reply {"ok":true,"pending":true}, got {"ok":true,"pending":false,"automated":true,"armed":false}
```

Several paths answer a multi-select Open dialog; more than one path to a
single-select dialog is refused (`-> refused Too_Many_Paths` expects that).
`filter N` reports which filter was chosen (`filter_index`).

A file that does not compile is refused before the window opens, exit 2:
`test typo.dtest:3: unknown step "press"; steps are ...`.

**When a test fails**, with or without `--trace`, the run stops and exits 1.
It prints the file and line, the test, the step as written, what was expected
and what was found, and the absolute path of a PNG of the window as the step
left it (`NAME.failure.png` in the app's working directory; every script
failure writes one):

```text
test broken-paragraph.dtest:31 failed (test "a composition in B survives a remote paragraph and a heading commit", step 30): expect revision "heading" == 2
  expected reply {"ok":true,"revision":2}, got {"ok":true,"id":1,"revision":1,"edits":[{"name":"rename","argument":"text"}]}
  capture /home/me/run/broken-paragraph.failure.png
  trace run.jsonl line 105 (the step starts at line 102)
```

The trace line is printed only with `--trace`. The examples are
`examples/{counter,menu-bar,paragraph-interleaving,file-shortcuts}/tests/portable/*.dtest`;
`tests/scripts/run_scripts.py` plays them and the failure above on every CI
host.

## The trace

JSON Lines: one record per thing that happened, in the order it happened.
Every record has `line` (its 1-based line number), `event`, `t_ms` (SDL ticks)
and `frame_serial`. Under `run_multi`, a record made while a window is
dispatched also has `window` (its ID), and `frame_serial` is that window's.

`frame_serial` is the host's frame build counter (see
[capture.md](capture.md)): it shows whether something rebuilt the frame. It
is **not** a document revision. When the app supplies `edits.revision_of`,
every record that names an object also has `revision`: that object's current
revision (`null` when the app has no `revision_of` or does not know the id).

| `event` | What | Fields |
| --- | --- | --- |
| `start` | The run began. | `script` (or null), `socket`, `control_stdin`, `video_driver`, `revisions` (whether `revision_of` is set); under `run_multi` also `windows` (how many `on_start` opened) |
| `input` | The host is about to handle an input event. | `origin` (`local`), `source`, `kind` (`key_down`/`key_up` with `key`, `mods`, `repeat`; `text`; `preedit` with `start`, `length`; `pointer_down`/`pointer_up` with `button`, `clicks`, `x`, `y`; `pointer_move`; `wheel`; `pinch`; `drop`; `close_request`; `focus_lost`), `focus` (the focused text field or null) and its `revision` |
| `input_refused` | The host refused an assistive request. | `input_line`, `reason` |
| `driver_request` | A driver request arrived. | `origin` (`driver`), `source` (`socket` or `script`), `request` (redacted) |
| `driver_reply` | Its reply, before any rebuild. | `request_line`, `applied`, `reply` (redacted) |
| `callback` | The host called the app. | `callback`, `origin`, `cause`, `action_origin`, the arguments, `result`, `revision` |
| `step`, `step_result` | A script step began and ended. | `step`, `verb`, `name`, `arg` / `step_line`, `id`, `point`, `reply`, `frame_serial_before`, `ok`, `error` |
| `exit` | The run ended. | `exit_code`, `signal` |

### Where input came from

Every input event is tagged as it enters SDL's queue (an SDL event watch,
which runs on the thread that queues the event), and the tag is matched when
the host handles it. The source is per thread: only the host's own thread,
while it plays a step or a `--control-stdin` line, tags input as injected.

- `script`: a `--script` step pushed it.
- `control_stdin`: a `--control-stdin` line pushed it.
- `device`: anything else, i.e. the platform's keyboard, pointer or IME.
- `accessibility`: a request from an assistive technology, recorded where
  the host performs it, with the element `id`: AT-SPI on Linux, UI
  Automation on Windows, and NSAccessibility on macOS (through the shared
  `a11y_action_*` and menu helpers). Kinds, the same on every OS:
  `a11y_activate`, `a11y_menu_activate`, `a11y_menu_open`, `a11y_text_replace`,
  `a11y_focus`, `a11y_select`. `a11y_menu_open` names the menu by
  `menu_index` and has no `id` or `revision`. A helper used inside another
  request (the focus a replace needs) belongs to that request. It is not an
  SDL event, so it is recorded where the host performs it.

  A request the host refuses is followed by an `input_refused` record with
  `input_line` and `reason`, and causes nothing. Reasons: `composing`,
  `disabled`, `not_editable`, `not_focusable`, `not_activatable`,
  `invalid_edit`, `rejected_by_app`; on macOS also `gone` (the element went
  away while the request was queued) and `host_failed` (a rebuild failed
  earlier in the same batch). macOS queues each request and checks it twice,
  when AppKit calls the host and again when the host applies it; a refusal at
  either point is recorded. A request AppKit refuses itself, before calling
  the host (for example a press on an element that offers no AXPress, or a
  write to an attribute it does not mark settable), never reaches the host
  and is not traced.

All three are local input. Pointer motion from the device is not recorded (it
would fill the trace); injected motion is. At most 512 tagged events can wait
in the queue; beyond that the oldest tags are dropped and those events are
reported as `device`.

### Callbacks and their cause

`cause` is the line of the `input` or `driver_request` record being handled
when the callback ran, and `origin` follows it: `local` for input, `driver`
for a request. A callback with no traced cause (a timer, a rebuild wake,
shutdown) has `origin` and `cause` null. `action_origin` is what
`current_action_origin()` returned to the app at that moment: `local` or
`driver` inside an `Action_Handler`, `none` elsewhere (for example in a
driver edit handler or `on_commit`), as that API documents.

Traced callbacks: `handle`, `undo`, `redo`, `commit`, `text_undo`,
`text_redo`, `key` (`App.on_key`), `dropdown`, `color`, `close_request`,
`edit` (`edits.handler`, the driver's preview/commit), `composition` and
`file_dialog` (a result delivered to a `File_Dialog_Callback`: `kind`,
`status`, `path_count`, `filter_index`; the callback record counts paths
rather than listing them). A dialog answered by a driver `dialog-answer` has
that request as its cause (the request itself is recorded as sent, with only
credentials redacted); a native panel's result has none.
Selection, hover, pointer and present notifications are not traced; they fire
on most frames.

`composition` records an IME composition starting and ending (`phase`). With
`App.on_composition` set, the record is the app's own notification
(`app_callback: true`), in the order the app sees it: on commit, `start`,
then `commit`, then `end`. Without it, the host's transitions are recorded at
the same points (`app_callback: false`).

```json
{"line":21,"event":"input","origin":"local","source":"script","kind":"preedit","text":"か","start":0,"length":1,"focus":7,"revision":1,...}
{"line":22,"event":"callback","callback":"composition","origin":"local","cause":21,"action_origin":"none","id":7,"phase":"start","app_callback":true,"revision":1,...}
{"line":25,"event":"input","origin":"local","source":"script","kind":"text","text":"か","focus":7,"revision":1,...}
{"line":26,"event":"callback","callback":"commit","origin":"local","cause":25,"action_origin":"none","id":7,"text":"abcdXか","result":true,"revision":2,...}
{"line":27,"event":"callback","callback":"composition","origin":"local","cause":25,"action_origin":"none","id":7,"phase":"end","app_callback":true,"revision":2,...}
{"line":32,"event":"driver_request","origin":"driver","source":"script","request":{"op":"commit","id":7,"edit":"set_rect","base_revision":2,"auth":"[redacted]",...},...}
{"line":33,"event":"callback","callback":"edit","origin":"driver","cause":32,"action_origin":"none","id":7,"edit":"set_rect","base_revision":2,"result":"Applied","revision":3,...}
```

### What the trace keeps out

- **Credentials.** In driver requests, replies and script step arguments,
  every value whose key contains `auth`, `token`, `secret`, `password`,
  `passwd`, `credential`, `cookie`, `session`, `signature`, `api_key`,
  `apikey`, `bearer` or `private_key` (any case) is replaced by
  `"[redacted]"`, at any depth. A request that is not JSON is recorded only
  as `{"unparsed_bytes": N}`.
- **App pointers.** Callback arguments are copied into the record while the
  callback runs; the trace keeps no `user_data`, no borrowed strings, nothing
  of the app's after the call returns. A plain `--trace` keeps nothing in
  memory once a record is written; only a `--script` run keeps the callback
  records since its last `calls` step. The tracer is installed before the
  window opens and removed only after the host's own teardown, so no callback
  can reach a removed tracer; records after `exit` (host teardown) are not
  written.

Typed text and IME text are recorded as they are: do not trace a session in
which someone types a password into the app.

### A trace that cannot be written

Every record is checked when written and when the file is closed. On the
first failure (a full disk, `--trace /dev/full`) the host prints
`trace PATH: write failed at line N: ERROR; the trace is incomplete`, stops
writing, and the run exits 1 even if everything else passed. A script stops
at once (`stopped at step K: the trace could not be written`); a live session
keeps running and exits 1 when it ends.

## When a step fails

The run stops at once and prints the step, what was expected and what was
found, and the trace line of its `step_result`:

```text
script broken-box-edit.json: step 9 (driver "a driver edit written against revision 1") failed: expected reply {"ok":true}, got {"ok":false,"error":"Stale_Revision","revision":2}
  trace build/box-edit-broken.jsonl line 35 (the step starts at line 31)
```

Lines 31 to 35 are everything the step caused (its redacted request and the
reply); the lines before them show why: the user's IME commit at revision 2,
caused by a script `text` input. The last record is `exit` with code 1.

## Examples

- `examples/counter/tests/scripts/counter.json`: the counter acceptance test
  (pointer, driver, keyboard).
- `examples/menu-bar/tests/scripts/*.json`: the menu-bar e2e scenarios
  "Escape closes a menu and the caret is where it was", "typing while a menu
  is open does not reach the field", and "Down then Enter runs the first item"
  (build with `-define:MENUS=true`).
- `examples/undo-chord/tests/scripts/undo-chord.json`: the whole undo-chord
  e2e, including the callbacks that prove a single undo.
- `examples/file-shortcuts/tests/scripts/open-dialog.json`: the Open
  shortcut asks for a dialog (#191) and a driver answers it; the trace shows
  the local `handle` and the `file_dialog` result caused by `dialog-answer`.
  `examples/file-shortcuts/tests/portable/file-dialogs.dtest` opens, saves,
  cancels and fails dialogs in the short form.
- `examples/box-edit/tests/scripts/box-edit.json`: typing, an IME composition
  (start, commit, end), revisions, a driver edit carrying a credential, and a
  stale driver edit refused.

`tests/scripts/run_scripts.py` builds them and plays every script. It breaks
a counter expectation and the box-edit driver revision on purpose and checks
each failure points at the right step and trace line. It also traces a live,
unscripted box-edit session (`--control-stdin` input and driver socket
requests together) and checks the provenance, origins, causes, revisions, IME
order and redaction.

## Limits

- Device input is tagged `device` by elimination (it was not pushed by the
  host). CI has no physical input, so that path is covered by a unit test of
  the tagging, not by a real keyboard.
- Other `App` callbacks (pointer, selection, hover, file drops, file dialogs)
  are not traced.

- Waits run on wall time with a timeout. A driver-controlled clock (#164)
  would let scripts advance time instead.
- A step that starts work on another thread (a background rebuild) is only
  waited for by a later `wait` step.
- There is no image strip or video of the checkpoints yet; `snap` writes
  single PNGs.
- `--script` cannot be combined with `--snap`/`--tree`; use `snap`/`tree`
  steps instead, or `--final-frame DIR` for the frame the script ends on
  ([verify.md](verify.md)).

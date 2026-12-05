# Editor replay

One command replays three participants editing one document in a real Dagda
window and saves a trace you can review afterwards:

```sh
python3 examples/editor-replay/tests/replay.py
```

It builds `examples/editor-replay` and `examples/dagda-client` with the pinned
compiler (`scripts/odin.sh`, or the `ODIN` environment variable on Windows), runs
the window with `SDL_VIDEODRIVER=dummy` unless you set another driver, and exits
`0` with `All editor-replay checks passed.` On Windows use `python` and set
`ODIN`, `LIB`, and `PATH` as the Windows CI steps do for the shared-text test.

## The document

[`fixtures/document.json`](fixtures/document.json) is the fixture. Its contract,
`dagda.editor-replay/v1`, is fixed by the app:

| id | role | starts |
| --- | --- | --- |
| 1 | `heading` | in the document |
| 2 | `paragraph.collaborator` | arrives during the replay, inserted above id 3 |
| 3 | `paragraph.writer` | in the document |

The app refuses a fixture whose ids or roles differ, or whose heading has a
newline. Id 4 (`status`) is not document content; it shows composition and
per-field revision and history counters so the driver can observe them.

## The scenario

1. **Writer** clicks paragraph 3, selects `OLD`, and starts composing
   (`preedit caf`, `preedit cafe`).
2. **Collaborator** (a worker thread standing in for a remote peer) inserts
   paragraph 2 above the writer during the writer's first preedit. The writer's
   paragraph moves down and keeps id 3.
3. **Driver** (separate `dagda-client` processes) previews a heading rename
   (read-only), commits it at the current revision, then sends a stale preview
   and a stale commit at the old revision. Both return
   `{"ok":false,"error":"Stale_Revision","revision":<current>}` and never
   reach the app.
4. The writer finishes composing `café`. It commits once, to paragraph 3.
5. The writer types the marker `[m1]` with no click in between: it lands right
   after `café`, so the field, focus, and caret survived the insert and the
   driver's edits. The IME area and the painted caret are checked against the
   writer's bounds in a screenshot. The app paints the caret in a color no
   glyph uses, and the replay sets `DAGDA_CARET_BLINK=0` so it stays visible.
6. The driver sends the app's `undo` edit to the heading. Undo is owned by the
   app and is per field: it reverts the rename and keeps the writer's and
   collaborator's later edits. The writer types `[m2]` (still focused), then
   presses Ctrl+Z (Cmd+Z on macOS), which removes only `[m2]`.
7. The app's callback log is checked for order, origin, target id, and the
   revision after each change; the window must quit with status 0.

`--list-assertions` prints each assertion id with what it checks.

## Evidence

Saved to `build/editor-replay-evidence/` (or `--out DIR`):

| File | Contents |
| --- | --- |
| `summary.json` | `status`, `failed_assertion`, `injected`, `trace_seq_of_failure`, platform, input source |
| `trace.jsonl` | one record per input, driver request and reply, bounded wait (timeout, polls, elapsed), snapshot, screenshot, and assertion, in order |
| `app-callbacks.jsonl` | the app's own log: `seq`, `kind`, `origin`, target `id` and `role`, `revision` and `history` after the callback, and whether it ran on the host thread |
| `frame-initial.json`, `frame-final.json` | semantic frame snapshots (driver `inspect`): ids, roles, bounds |
| `screenshot-composing.png`, `screenshot-marker.png`, `screenshot-final.png` | the window mid-preedit, after the marker, and at the end |

Origins in the callback log: `local.text-input` (text commits and composition
start/end), `local.undo-key`, `driver` (validate for preview and commit,
then commit), and `collaborator.worker`.

**Document text.** Without `--diagnostic-text`, no document text is written to
the JSON evidence: every text value becomes `{"len": <utf-8 bytes>, "fnv":
<FNV-1a 64>}`, the app logs the same digest, and the replay fails assertion
`P01` if any fixture or expected text appears in those files. Pass
`--diagnostic-text` to add the text alongside each digest. The screenshots show
the fixture's text as pixels.

**Input source.** Every input is an SDL event injected through the host's
`--control-stdin` channel, and every input record says `"source":
"injected-sdl"`. In that mode the host detaches its native IME window, so this
replay does not exercise a native input method. For native macOS IME see
`examples/composition-conflict/tests/macos_native_ime_probe.py`.

## Finding a failure

```sh
python3 examples/editor-replay/tests/replay.py --inject-failure A07.writer-commits-once
# FAILED A07.writer-commits-once (injected): writer text (expected {...}, actual {...})
#   trace: build/editor-replay-evidence/trace.jsonl (seq 52)
```

`--inject-failure` compares that one assertion against a sentinel instead of its
real expectation; the fixture, the app, and the document contract do not change.
`summary.json` names the assertion, and `trace_seq_of_failure` is the `seq` of
its `"status":"FAIL"` record in `trace.jsonl`, which carries `"injected":
true`. A real failure looks the same with `"injected": false`. On any failure
the replay also saves `frame-final.json` and `screenshot-failure.png`.
`tests/failure_trace_test.py` checks all of this.

## Tests

```sh
./scripts/odin.sh test examples/editor-replay -collection:dagda=.   # fixture contract, stale checks, selective undo
python3 examples/editor-replay/tests/replay.py                     # the replay
python3 examples/editor-replay/tests/failure_trace_test.py         # an injected failure is identifiable
```

Run the Odin tests from the repository root; they read the fixture by relative
path.

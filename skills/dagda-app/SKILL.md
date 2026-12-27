---
name: dagda-app
description: Build or change a native desktop app on the Dagda UI framework for Odin (dagda-framework/dagda), starting from examples/counter and checking the result through the Dagda driver. Use when a task says Dagda, or edits a repository that has dagda/sdlhost and scripts/odin.sh. Not for other Odin projects or other UI toolkits.
---

# Build a Dagda app

Work from the root of a Dagda checkout. Read `AGENTS.md` there first; it
holds the rules this skill relies on. All paths below are relative to
the checkout root.

## Starter prompt

> Build a <thing> with Dagda (https://github.com/dagda-framework/dagda).
> Start from examples/counter and check your work with the driver.

## Workflow

1. **Set up once.** Install the prerequisites in
   `docs/first-app.md#prerequisites`, then `bash scripts/setup-odin.sh`.
2. **Pick the app directory** and set `APP_DIR` to it.
   - *Changing an existing app:* set `APP_DIR` to its directory and
     edit its files in place. Do not copy anything over them.
   - *New app:* copy the counter into a new, unused directory. Plain
     `mkdir` fails if the directory exists, and `&&` then stops the
     `cp`, so an existing app is never overwritten:

   ```sh
   APP_DIR=apps/my-app
   mkdir -p "$(dirname "$APP_DIR")" build
   mkdir "$APP_DIR" && cp examples/counter/main.odin "$APP_DIR/main.odin"
   ```

3. **Change the model, view and handler** in `$APP_DIR`.
   Keep the shape: an app struct that owns all state and backing
   storage, a view proc that fills `elements` from it, and one
   `handle` proc for actions. Element kinds are in
   `dagda/element.odin`; for a feature beyond labels and buttons, find
   the matching `examples/<feature>/` and its guide in `docs/`.
4. **Build with the pinned compiler** and fix every error:

   ```sh
   mkdir -p build
   BIN=build/$(basename "$APP_DIR")
   ./scripts/odin.sh build "$APP_DIR" -collection:dagda=. -out:"$BIN"
   ./scripts/odin.sh build examples/dagda-client -collection:dagda=. -out:build/dagda-client
   ```

5. **Check through the driver.** Run the real app headless on a socket,
   inspect it and invoke actions from a separate process, and assert
   what changed. Replace the IDs, roles and expected text with your
   app's:

   ```sh
   SOCK_DIR=$(mktemp -d /tmp/dagda-app.XXXXXX)
   SOCK=$SOCK_DIR/app.sock
   SDL_VIDEODRIVER=dummy "./$BIN" --socket "$SOCK" &
   PID=$!
   for _ in $(seq 100); do [ -S "$SOCK" ] && break; sleep 0.1; done
   ./build/dagda-client "$SOCK" inspect
   ./build/dagda-client "$SOCK" invoke 2 activate
   ./build/dagda-client "$SOCK" inspect counter.value | grep '"text":"1"'
   ./build/dagda-client "$SOCK" tree | grep '"drawn":{'
   ./build/dagda-client "$SOCK" capture --out "$BIN-after-invoke.png"
   kill "$PID"; wait "$PID"
   rmdir "$SOCK_DIR"
   ```

   Then look at the pixels, which `inspect` cannot check: overlap,
   clipping, colours. Render the first frame headlessly and open the
   PNG; the tree gives each element's `drawn` rectangle and `clip`:

   ```sh
   "./$BIN" --snap "$BIN.png" --tree "$BIN.json"
   grep '"drawn":{' "$BIN.json"
   ```

   Take a snapshot before a change and one after it. For the same
   state, fonts and window size the PNGs are byte-identical, so any
   difference is your change. See `docs/capture.md`.

   Check every action the app offers this way, and that IDs are the
   same before and after each action. For pointer or keyboard input,
   start the app with `--control-stdin` and follow
   `examples/counter/tests/acceptance_test.py`.
6. **Report** the commands you ran, the driver output that shows
   the app works, and the PNG you looked at. Do not report success
   from a build alone.

## Common mistakes

- Calling a system `odin`. Use `./scripts/odin.sh`; the build needs
  `-collection:dagda=.`. App work never changes `dagda.lock`; see
  AGENTS.md for a deliberate compiler upgrade.
- IDs taken from a loop index, so they shift when a list changes.
  Store each item's ID with the item.
- Returning `elements[:]` of a local array, or text formatted into a
  local buffer. The view is borrowed; back it with app struct fields.
- Storing `fmt.tprintf` text in app state from `handle` or another
  callback. The host frees that temp memory at the end of the loop
  pass; only a builder's temp memory lasts until the next rebuild.
- Changing app state or calling SDL from a worker thread. Update the
  model under a lock and call `sdlhost.request_rebuild`, one of the
  few procs safe from any thread (`examples/worker-rebuild`).
- Writing to a `controls.Ui`'s tables (`ui.elements`,
  `ui.button_styles`) to add or restyle a control. Use the widget procs
  (`widget_begin`, `element`, `button_style_of`, `set_toggle`) in
  docs/controls.md, `disabled = true` and `set_density`.
- Copying the counter over an app that already exists.
- A separate code path for agents. Clicks and `invoke` share `handle`.
- Waiting on a window with no display. Set `SDL_VIDEODRIVER=dummy`.
- Leaving the app running. `kill` it (it exits 0 and removes its
  socket) or send `quit` on `--control-stdin`.

## Installing this skill

Copy this directory into your agent's skills folder. For Claude Code,
for all projects (use `.claude/skills/` in a repository instead to
scope it to that project):

```sh
mkdir -p ~/.claude/skills
cp -R skills/dagda-app ~/.claude/skills/
```

Other agents read the same `SKILL.md` format from their own folder.
For example, Codex (optional):

```sh
mkdir -p "${CODEX_HOME:-$HOME/.codex}/skills"
cp -R skills/dagda-app "${CODEX_HOME:-$HOME/.codex}/skills/"
```

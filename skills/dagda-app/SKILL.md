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
2. **Copy the counter.** Make the app its own package directory:

   ```sh
   NAME=my-app
   mkdir -p "apps/$NAME" build
   cp examples/counter/main.odin "apps/$NAME/main.odin"
   ```

3. **Change the model, view and handler** in `apps/$NAME/main.odin`.
   Keep the shape: an app struct that owns all state and backing
   storage, a view proc that fills `elements` from it, and one
   `handle` proc for actions. Element kinds are in
   `dagda/element.odin`; for a feature beyond labels and buttons, find
   the matching `examples/<feature>/` and its guide in `docs/`.
4. **Build with the pinned compiler** and fix every error:

   ```sh
   ./scripts/odin.sh build "apps/$NAME" -collection:dagda=. -out:"build/$NAME"
   ./scripts/odin.sh build examples/dagda-client -collection:dagda=. -out:build/dagda-client
   ```

5. **Check through the driver.** Run the real app headless on a socket,
   inspect it and invoke actions from a separate process, and assert
   what changed. Replace the IDs, roles and expected text with your
   app's:

   ```sh
   SOCK_DIR=$(mktemp -d /tmp/dagda-app.XXXXXX)
   SOCK=$SOCK_DIR/app.sock
   SDL_VIDEODRIVER=dummy "./build/$NAME" --socket "$SOCK" &
   APP=$!
   for _ in $(seq 100); do [ -S "$SOCK" ] && break; sleep 0.1; done
   ./build/dagda-client "$SOCK" inspect
   ./build/dagda-client "$SOCK" invoke 2 activate
   ./build/dagda-client "$SOCK" inspect counter.value | grep '"text":"1"'
   kill "$APP"; wait "$APP"
   rmdir "$SOCK_DIR"
   ```

   Check every action the app offers this way, and that IDs are the
   same before and after each action. For pointer or keyboard input,
   start the app with `--control-stdin` and follow
   `examples/counter/tests/acceptance_test.py`.
6. **Report** the commands you ran and the driver output that shows
   the app works. Do not report success from a build alone.

## Common mistakes

- Calling a system `odin`, or changing `dagda.lock`. Use
  `./scripts/odin.sh`; the build needs `-collection:dagda=.`.
- IDs taken from a loop index, so they shift when a list changes.
  Store each item's ID with the item.
- Returning `elements[:]` of a local array, or text formatted into a
  local buffer. The view is borrowed; back it with app struct fields.
- Changing app state or calling SDL from a worker thread. Update the
  model under a lock and call `sdlhost.request_rebuild`
  (`examples/worker-rebuild`).
- A separate code path for agents. Clicks and `invoke` share `handle`.
- Waiting on a window with no display. Set `SDL_VIDEODRIVER=dummy`.
- Leaving the app running. `kill` it (it exits 0 and removes its
  socket) or send `quit` on `--control-stdin`.

## Installing this skill

Copy this directory into your agent's skills folder, for example
`cp -r skills/dagda-app ~/.claude/skills/` (Claude Code, all projects)
or `.claude/skills/` in your own app's repository.

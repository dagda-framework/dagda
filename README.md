<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/dagda-wordmark-dark.svg">
    <img alt="Dagda" src="assets/brand/dagda-wordmark.svg" width="240">
  </picture>
</h1>

**Build native desktop apps that people and agents can use at the same time.** Dagda is a UI framework for Odin on Linux, macOS, and Windows. A person works in the window. An agent connects over a local socket, finds controls by role, and calls the actions your app exposes. Both work on the same live document, and the person keeps the keyboard.

[Build your first app](docs/first-app.md) · [Run the shared editing demo](#try-shared-editing) · [Latest release](https://github.com/dagda-framework/dagda/releases/latest)

### Keep typing while an agent edits

In the slide-title demo, you’re composing **é** when an agent tries to rename the title you’re editing.

| The agent… | What you see in the window |
| --- | --- |
| Previews a rename of your title | The marked **e** stays under the caret. The title and its undo history are unchanged. |
| Tries to commit the rename | The app replies `Busy_Composing`. You can keep typing. |
| Renames a different slide | The other title changes to **Agent Beta**. You finish **Alpha é** in one edit. |

The app decides which edits it accepts. An external client can read the current revision and retry when you finish. The same driver also lets a coding agent click a control, inspect the resulting state, and capture the pixels in a headless test. [See the captured frame](assets/demos/shared-editing.png) · [Read the example](examples/composition-conflict/main.odin)

### Try shared editing

From a Linux checkout with the [prerequisites installed](docs/first-app.md#prerequisites), run:

```sh
bash scripts/setup-odin.sh
SDL_VIDEODRIVER=dummy python3 examples/composition-conflict/tests/e2e_composition_conflict.py
```

This builds the app and a separate driver client, runs the interaction above with scripted input, and saves screenshots in `build/conflict-capture/`. Open `04-after-b-edit.png` to see the marked text and the agent’s edit in the same frame. For a window you can drive yourself, follow the [counter walkthrough](docs/first-app.md) on Linux x86-64, Apple Silicon macOS, or Windows x64 (developer preview).

## Documentation

| I want to… | Start here |
| --- | --- |
| Create an app and rebuild on save | [Project setup and the development loop](docs/dev-loop.md) with `dagda new` and `dagda dev` |
| Build an editor or toolbar | [Editing across style boundaries](docs/styled-editing.md), [controls](docs/controls.md), [theming menus and toolbars](docs/host-chrome.md), [keyboard menus for selected objects](docs/object-context-menus.md), [field context menus with spelling](docs/object-context-menus.md#editable-fields), and [modifier-clicks on editable objects](docs/modifier-clicks.md) |
| Drive a running app | [CLI guide](docs/cli.md) for discovery, inspection, and actions over the local driver |
| Find a layout or input problem | [In-window inspector](docs/inspector.md), [input scripts and traces](docs/scripts.md), and [`dagda verify`](docs/verify.md) for checks across window sizes, themes, and text scales |
| Understand or tune rendering | [Dense text rendering and glyph atlas](docs/glyph-atlas.md), [dirty-region partial repaints](docs/dirty-regions.md), and [smooth images](docs/smooth-images.md) |
| Ship an app | [Packaging and signing](docs/packaging.md) for Linux AppImage, macOS DMG, and Windows installer builds, and [signed in-app updates](docs/updates.md) |
| Work on a Dagda app with a coding agent | [Repository guide](AGENTS.md) and [installable app-authoring skill](skills/dagda-app/SKILL.md) |

Browse the [feature guides](docs/) or [runnable examples](examples/) for more.

## Quick start

The counter guide includes [platform prerequisites](docs/first-app.md#prerequisites) and a [Windows PowerShell walkthrough](docs/first-app.md#on-windows-powershell). For an existing app, see the [upgrade notes](docs/upgrading.md).

### Try a revision-checked edit on Linux

From a clean checkout on Linux x86-64 you need the tools the pinned Odin installer uses (Python 3, curl, and tar) plus SDL3, FreeType, and a sans-serif TrueType font:

```sh
# Debian / Ubuntu
sudo apt-get install -y python3 curl tar libsdl3-dev libfreetype-dev fonts-liberation
# Arch Linux:  pacman -S python curl tar sdl3 freetype2 ttf-liberation
# Fedora:      dnf install python3 curl tar SDL3-devel freetype-devel liberation-sans-fonts

bash scripts/setup-odin.sh   # installs the pinned Odin compiler from dagda.lock
mkdir -p build
./scripts/odin.sh build examples/title-window -collection:dagda=. -out:build/title-window
./scripts/odin.sh build examples/title-driver-client -collection:dagda=. -out:build/title-client
```

Then use two terminals. In **Terminal 1**, create a fresh private socket directory, print the copyable socket assignment, and start the window:

```sh
SOCK_DIR=$(mktemp -d /tmp/dagda-title.XXXXXX)
SOCK=$SOCK_DIR/title.sock
echo "SOCK=$SOCK"
./build/title-window --socket "$SOCK"
```

The `echo` prints one line like `SOCK=/tmp/dagda-title.AbCdEf/title.sock`, and the window then prints `Listening /tmp/dagda-title.AbCdEf/title.sock`. Leave the window running.

In **Terminal 2**, paste the exact `SOCK=...` line Terminal 1 printed (your directory name will differ), start the watcher, and wait until it prints the revision-0 snapshot before running the edit commands in the same terminal:

```sh
SOCK=/tmp/dagda-title.AbCdEf/title.sock   # paste the line Terminal 1 printed
./build/title-client "$SOCK" watch slide.title &
# wait for this snapshot to print before continuing:
# {"ok":true,"id":1,"revision":0,"text":"Quarterly results","role":"slide.title"}

./build/title-client "$SOCK" inspect slide.title
./build/title-client "$SOCK" preview 1 0 "Revenue grew 12%"
./build/title-client "$SOCK" commit 1 0 "Revenue grew 12%"
# the watcher prints: {"event":"commit","id":1,"revision":1,"text":"Revenue grew 12%"}
```

Now click the title in the window if it is not already focused and press **Ctrl+Z**. The window restores “Quarterly results”, keeps keyboard focus, and the watcher in Terminal 2 prints:

```json
{"event":"undo","id":1,"revision":2,"text":"Quarterly results"}
```

To clean up, close the window. The window removes its own socket file on shutdown, the watcher sees the connection close (EOF) and exits on its own, and Terminal 1 — which still has `SOCK_DIR` set — can then remove the empty directory:

```sh
# Terminal 1, after closing the window:
rmdir "$SOCK_DIR"
```

A preview never changes the document, and a commit based on an old revision is rejected with `Stale_Revision` and the current revision, so a person's edit made between preview and commit always survives.

## Headless example

The same model also runs without a window. From the repository root:

```sh
./scripts/odin.sh run examples/shared-title -collection:dagda=.
```

The example starts with a known title, prints its role and ID, and tries two edits based on revision zero.

```text
Inspect  slide.title #1 at revision 0: Quarterly results
Preview  Revenue grew 12% (document still reads "Quarterly results")
Commit   revision 1: Revenue grew 12%
Retry    Stale_Revision (document still reads "Revenue grew 12%")
```

## See what the window draws

To capture the counter's first frame, run these commands from the Dagda checkout on Linux or macOS after installing the prerequisites and pinned compiler:

```sh
mkdir -p build
./scripts/odin.sh build examples/counter -collection:dagda=. -out:build/counter
./build/counter --snap build/counter.png --tree build/counter.json
```

Open `build/counter.png` to see the pixels. In `build/counter.json`, find `counter.increment` to see where the button was drawn. The capture runs without a display server. Apps that use the SDL host's standard argument parser support these flags. The Linux `title-window` demo above uses its own command-line interface. [Capture guide](docs/capture.md)

`app --trace run.jsonl` records a run as JSON Lines: each input event with
where it came from (device, `--control-stdin`, script), each driver request
(credentials redacted), and the app callbacks each caused, with the edit
revision. `app --script steps.json` plays clicks, keys, text, IME
composition, driver requests, waits and expectations in the running window; a
failed step names itself and its trace line. See [docs/scripts.md](docs/scripts.md).

## Read the Odin

The example discovers the title by its semantic role. Dagda supplies the target, which carries the discovered object ID and the document revision the caller saw. The title model owns both strings.

```odin
snap := title_model.snapshot(&model)
objects := [1]dagda.Object_Info{snap.object}
ids: [1]dagda.Object_Id
written, total := dagda.find_by_role(objects[:], "slide.title", ids[:])
if written != 1 || total != 1 {
	panic("Expected exactly one slide.title object")
}

target := dagda.Action_Target{id = ids[0], base_revision = snap.revision}
```

A preview clones the proposed text into storage the preview itself owns, so the document still reads the old title and discarding the preview changes nothing. Commit checks the ID and revision before installing its own copy of the new text.

```odin
p, preview_err := title_model.preview(&model, target, "Revenue grew 12%")
if preview_err != .None {
	panic("Example preview failed")
}
defer title_model.preview_destroy(&p)
fmt.printf("Preview  %s (document still reads %q)\n", p.text, title_model.snapshot(&model).text)

if err := title_model.commit(&model, target, "Revenue grew 12%"); err != .None {
	panic("Example commit failed")
}
```

In the final line of the demo, retrying the original target returns `Stale_Revision`. Checking the revision before writing gives the caller a chance to read the new headline and reconsider its edit. [Full example](examples/shared-title/main.odin) · [Title model](examples/title-model/title_model.odin) · [Title window](examples/title-window/README.md) · [Local driver](examples/title-driver/README.md) · [Dagda core](dagda/core.odin)

For measurements, see [build and runtime footprint](docs/benchmarks/README.md) and [editor input through SDL frame submission](docs/benchmarks/editor-frame/README.md).

## Design influences

This design draws on GPUI's custom native views, focus handling, and typed actions, and on Exact's driver for inspecting and exercising a running app. [GPUI](https://github.com/zed-industries/zed/tree/main/crates/gpui) · [Exact’s agent loop](https://github.com/expo/exact#the-agent-loop)

## License

Dagda is licensed under the [Apache License, Version 2.0](LICENSE).

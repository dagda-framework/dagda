<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/dagda-wordmark-dark.svg">
    <img alt="Dagda" src="assets/brand/dagda-wordmark.svg" width="240">
  </picture>
</h1>

**Build native desktop apps that people and agents can use at the same time.** Dagda is a UI framework for Linux, macOS and Windows, built in Odin. A person works in the window. An agent connects over a local socket, finds controls by role, and calls the actions your app exposes. Both work on the same live document, and the person keeps the keyboard.

[Build your first app](docs/first-app.md) · [Run the shared editing demo](#try-shared-editing) · [Latest release](https://github.com/dagda-framework/dagda/releases/latest)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/demos/controls-gallery-dark.png">
  <img alt="The Dagda controls gallery: a sidebar of control families beside cards of live buttons, toggles, a slider, a text field, tabs and a list" src="assets/demos/controls-gallery-light.png" width="960">
</picture>

<sub>The [controls gallery](examples/controls-gallery/) in the default theme, captured headlessly with `DAGDA_CONTENT_SCALE=2 ... --snap`. Every control in it is also reachable through the driver.</sub>

## What you get

- **One handler for people and agents.** A click and a driver `invoke` reach the same `handle` proc. Elements have stable IDs and dotted roles (`counter.value`), so an agent finds them with `inspect` the way a test would.
- **Edits that respect the person typing.** Previews never change the document, commits are checked against the revision the caller saw, and an edit is refused while the person is composing text.
- **Native windows.** Menus, tray icons, notifications, IME, accessibility roles, window materials (Mica, vibrancy, compositor blur), multiple windows and display scaling on all three platforms.
- **A control set and a component kit.** Buttons, toolbars, lists, outlines, tabs, sliders, split panes, text fields, dialogs, Select, a fuzzy Combobox, toasts and a sidebar, all keyboard-operable and restyled by [skins](docs/skins.md).
- **Pixels you can check.** Any app renders its first frame headlessly with `--snap`, byte-identical for the same state. `dagda verify` checks layouts across window sizes, themes and text scales.

## Keep typing while an agent edits

In the slide-title demo, you're composing **é** when an agent tries to rename the title you're editing.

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

This builds the app and a separate driver client, runs the interaction above with scripted input, and saves screenshots in `build/conflict-capture/`. Open `04-after-b-edit.png` to see the marked text and the agent's edit in the same frame.

## Quick start

Install the [prerequisites](docs/first-app.md#prerequisites) for your platform (Python 3, curl, tar, SDL3, FreeType and a sans-serif font), then, from a Dagda checkout:

```sh
bash scripts/setup-odin.sh   # the pinned Odin compiler from dagda.lock, into .tools/
./scripts/odin.sh build tools/dagda -collection:dagda=. -out:build/dagda
./build/dagda new ~/src/my-app
cd ~/src/my-app
/path/to/dagda/build/dagda dev
```

`dagda new` writes a small app with menus, a field and a button, its tests, and a CI workflow for Linux, macOS and Windows. `dagda dev` builds and runs it, then rebuilds and restarts it each time you save; the window comes back where it was. [Dev loop guide](docs/dev-loop.md)

To learn the model step by step, follow the [counter walkthrough](docs/first-app.md), with a [Windows PowerShell version](docs/first-app.md#on-windows-powershell). Supported targets are Linux x86-64, Apple Silicon macOS and Windows x64 (developer preview). Upgrading an existing app? See the [upgrade notes](docs/upgrading.md).

## Drive and capture an app

Start any app with `--driver`, then reach it from another process. This is the loop an agent runs against the counter:

```sh
./scripts/odin.sh build examples/counter -collection:dagda=. -out:build/counter
export DAGDA_RUNTIME_DIR=$(mktemp -d)        # private, for this session
build/counter --driver &
build/dagda wait    --app counter --wait 10 --json
build/dagda invoke  --app counter --role counter.increment --json
build/dagda inspect --app counter --role counter.value --json    # "text":"1"
build/dagda capture --app counter --out build/counter.png --json # then look at it
```

Without a display, `--snap` and `--tree` render the first frame to a PNG and write the same tree an agent sees:

```sh
build/counter --snap build/counter.png --tree build/counter.json
```

`--trace run.jsonl` records every input, driver request and callback a run caused, and `--script steps.json` replays clicks, keys, text and IME composition in a live window. [CLI guide](docs/cli.md) · [Capture guide](docs/capture.md) · [Scripts and traces](docs/scripts.md)

## Headless example

The same document model also runs without a window. From the repository root:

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

The retry fails because the document moved on: checking the revision before writing gives the caller a chance to read the new title and reconsider. [Full example](examples/shared-title/main.odin) · [Title model](examples/title-model/title_model.odin) · [A window and a driver client for the same title](examples/title-window/README.md)

## Documentation

| I want to… | Start here |
| --- | --- |
| Create an app and rebuild on save | [The dev loop](docs/dev-loop.md) (`dagda new`, `dagda dev`) and the [counter walkthrough](docs/first-app.md) |
| Use ready-made controls | [Controls](docs/controls.md), the [component kit](docs/component-kit.md) (dialogs, Select, Combobox, toasts, split view, sidebar), [data tables](docs/data-table.md) and [skins](docs/skins.md) |
| Build an editor | [Styled editing](docs/styled-editing.md), [multiline text](docs/multiline-text.md), [spelling](docs/spelling.md), [object context menus](docs/object-context-menus.md) and [modifier-clicks](docs/modifier-clicks.md) |
| Make it look native | [Window materials](docs/window-materials.md), [backdrop blur](docs/backdrop-blur.md), [themed menus and toolbars](docs/host-chrome.md), [native menus](docs/native-menus.md), [tray](docs/tray.md), [notifications](docs/notifications.md) and [appearance](docs/appearance.md) |
| Drive a running app | The [CLI guide](docs/cli.md) for discovery, inspection and actions, and [driver permissions](docs/driver-permissions.md) |
| Find a layout or input problem | The [in-window inspector](docs/inspector.md), [scripts and traces](docs/scripts.md), and [`dagda verify`](docs/verify.md) |
| Understand rendering | The [glyph atlas](docs/glyph-atlas.md), [dirty-region repaints](docs/dirty-regions.md), [shadows](docs/shadows.md) and [smooth images](docs/smooth-images.md) |
| Ship an app | [Packaging and signing](docs/packaging.md) (AppImage, DMG, Windows installer), [the Windows installer](docs/installer.md) and [signed in-app updates](docs/updates.md) |
| Work on an app with a coding agent | The [repository guide](AGENTS.md) and the installable [app-authoring skill](skills/dagda-app/SKILL.md) |

Browse all [feature guides](docs/) and [runnable examples](examples/). For measurements, see [build and runtime footprint](docs/benchmarks/README.md) and [editor input through frame submission](docs/benchmarks/editor-frame/README.md).

## Design influences

This design draws on GPUI's custom native views, focus handling, and typed actions, and on Exact's driver for inspecting and exercising a running app. [GPUI](https://github.com/zed-industries/zed/tree/main/crates/gpui) · [Exact's agent loop](https://github.com/expo/exact#the-agent-loop)

## License

Dagda is licensed under the [Apache License, Version 2.0](LICENSE).

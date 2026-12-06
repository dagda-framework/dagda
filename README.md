<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/dagda-wordmark-dark.svg">
    <img alt="Dagda" src="assets/brand/dagda-wordmark.svg" width="240">
  </picture>
</h1>

Dagda is an experimental native UI framework for Odin, designed for applications that people and agents can operate together. In a slide editor, the headline on the canvas and the title in the outline represent the same object. The goal is for a person to edit it in either view, for an agent to propose a rename while the person works, and for either of them to undo the change.

**New here?** [Build your first native Dagda app](docs/first-app.md) — a counter window from your own Odin project, clicked once by hand and once by an agent.

**Shipping one?** [Package, sign and release a Dagda app](docs/packaging.md) — an AppImage, a macOS `.dmg` and a Windows installer that run on machines without developer tools.

**Upgrading one?** [Upgrade notes](docs/upgrading.md) — what to change in your app when a Dagda release changes an API it uses, starting with the `sdlhost.Key.Enter` member added in v0.5.0.

**Coding agent?** Read [AGENTS.md](AGENTS.md); the installable app-authoring skill is [skills/dagda-app](skills/dagda-app/SKILL.md).

Today, on Linux and Apple Silicon macOS, one SDL3 window shows an editable slide title backed by a shared title model, and a terminal client can inspect, preview, and commit a rename over a local socket while a second client watches committed changes. Typing, text composition, and keyboard undo in the window operate on the same model, and the window keeps keyboard focus when an external edit lands. Windows x64 support is a developer preview: the native counter, the generic driver, and shared-text editing run there (verified on a Windows x64 CI runner with injected input), and the [PowerShell walkthrough](docs/first-app.md#on-windows-powershell) in the first-app guide is the way in.

## Quick start

### Windows x64 (developer preview)

In PowerShell, from a fresh checkout, the walkthrough in
[On Windows (PowerShell)](docs/first-app.md#on-windows-powershell)
covers the whole path: MSVC C++ tools from Visual Studio
2022, SDL3 and FreeType from vcpkg, the pinned Odin compiler
via `scripts/setup-odin.ps1`, making the vcpkg import
libraries and runtime DLLs available, then building the
guide's counter and `dagda-client.exe` and driving it from
a second terminal.

### macOS (Apple Silicon)

Install SDL3 and FreeType — the setup the macOS CI job uses (Python 3, curl, and tar come with the Xcode Command Line Tools or Homebrew, and the host finds a system font, so no font package is needed):

```sh
brew install sdl3 freetype
```

Then follow [Build your first native Dagda app](docs/first-app.md) for the Dagda checkout, pinned Odin setup, build, and two-terminal counter walkthrough.

### Linux

For repeated native counter and editor measurements, see [Build and runtime footprint](docs/benchmarks/README.md).

From a clean checkout on Linux x86-64 you need the tools the pinned Odin installer uses (Python 3, curl, tar, sha256sum) plus SDL3, FreeType, and a sans-serif TrueType font:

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

`app --snap a.png --tree a.json` renders any Dagda app's first frame
headlessly, with no display server, and writes the PNG and a tree of where
each element is painted. Two runs of an app with deterministic content and the
same fonts and configuration write byte-identical PNGs. A running app
started with `--socket` answers `dagda-client PATH capture [id] --out a.png` and
`dagda-client PATH tree`. See [docs/capture.md](docs/capture.md).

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

For native editor frame timings and work counts, see [Editor input through SDL frame submission](docs/benchmarks/editor-frame/README.md).

## Where this goes next

The desktop API keeps an object's meaning alongside its geometry. A chart can expose its series and layout constraints. A view can report where the legend landed and whether a label was clipped. An agent editing the chart could inspect the series, invoke a typed action, and check a rendered preview. An agent testing the UI could reach the same action through keyboard input or a drag. Each window would keep its own focus, selection, and text composition.

This design draws on GPUI's custom native views, focus handling, and typed actions, and on Exact's driver for inspecting and exercising a running app. [GPUI](https://github.com/zed-industries/zed/tree/main/crates/gpui) · [Exact’s agent loop](https://github.com/expo/exact#the-agent-loop)

Broader widgets, rich text, and a general inspector remain future work; the working slices today are the Linux window, the Apple Silicon macOS window, the Windows x64 developer preview, the local driver, and the shared undo above.

## License

Dagda is licensed under the [Apache License, Version 2.0](LICENSE).

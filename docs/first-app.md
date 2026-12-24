# Build your first native Dagda app

This guide builds a counter window from an Odin project that lives
**outside** the Dagda checkout. The whole app is one `main.odin`:
the app owns the count, the view declares a label and a button with
stable IDs, and a window click and an agent invocation reach the
same action handler.

## Prerequisites

Linux x86-64, macOS on Apple Silicon (arm64), or Windows x64,
plus:

- The tools Dagda's pinned Odin installer needs: Python 3,
  curl, and tar. The installer verifies the pinned archive
  with Python's hashlib, so no GNU checksum tool is needed
  on either platform.
- SDL3 and FreeType. Apps draw their interface in Inter, which
  Dagda compiles into every app, so they need no font package.
  The Linux commands below also install Liberation Sans: Dagda's
  own test suites use it, and so does a headless run with
  `DAGDA_UI_FONT=system` (see [docs/appearance.md](appearance.md#2-platform-font-defaults--fallback-chain)).
  - Debian / Ubuntu: `sudo apt-get install -y libsdl3-dev libfreetype-dev fonts-liberation`
  - Arch Linux: `pacman -S sdl3 freetype2 ttf-liberation`
  - Fedora: `dnf install SDL3-devel freetype-devel liberation-sans-fonts`
  - macOS (Apple Silicon): `brew install sdl3 freetype` — the
    same setup the macOS CI job uses. Python 3, curl, and
    tar come with the Xcode Command Line Tools
    (`xcode-select --install`) or Homebrew.
On macOS, that dependency step is this runnable command:

```sh
brew install sdl3 freetype
```

- On Windows x64: the MSVC C++ tools (Visual Studio 2022 or
  its Build Tools with the *Desktop development with C++*
  workload), PowerShell, and SDL3 and FreeType for
  `x64-windows` from vcpkg. The full PowerShell walkthrough
  is [On Windows](#on-windows-powershell) below; it uses the
  repository's pinned `scripts/setup-odin.ps1` and
  `scripts/odin.ps1`, so no separate Odin download is needed.

- A Dagda checkout. Below, `$DAGDA` is its path. The pinned
  installer picks the macOS ARM64 compiler automatically on
  an Apple Silicon machine:

```sh
git clone https://github.com/dagda-framework/dagda.git
export DAGDA="$PWD/dagda"
bash "$DAGDA/scripts/setup-odin.sh"   # installs the pinned Odin compiler
```

## Directory layout

```text
my-counter/
└── main.odin
```

No other files are needed. Your project imports Dagda packages
through the `dagda` collection, which the build command points at
the checkout — Dagda itself is never copied into your project.

## The app

Save this as `my-counter/main.odin`:

```odin
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

Counter :: struct {
	count:     int,
	label_buf: [32]u8,
	elements:  [2]dagda.Element,
}

counter_view :: proc(user_data: rawptr) -> dagda.View {
	c := (^Counter)(user_data)
	text := fmt.bprintf(c.label_buf[:], "%d", c.count)
	c.elements = {
		{info = {id = 1, role = "counter.value"}, kind = .Label, text = text},
		{info = {id = 2, role = "counter.increment"}, kind = .Button, text = "Increment"},
	}
	return {elements = c.elements[:]}
}

counter_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	c := (^Counter)(user_data)
	if id == 2 && action == .Activate {
		c.count += 1
		return true
	}
	return false
}

main :: proc() {
	counter: Counter
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: counter [--socket <socket-path>]")
		os.exit(2)
	}
	app := sdlhost.App{
		title     = "Dagda — Counter",
		width     = 360,
		height    = 180,
		user_data = &counter,
		view      = counter_view,
		handle    = counter_handle,
	}
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
```

Three ideas to notice:

1. **The app owns the count.** `Counter.count` is plain app
   state; Dagda never stores it. The view re-reads it on rebuild.
2. **Stable IDs and roles.** The label is always element `1`
   (`counter.value`) and the button always element `2`
   (`counter.increment`), however the window is resized.
3. **One handler, two callers.** A pointer click resolves to
   element `2`'s `Activate` action, and an agent invoking that
   same ID calls `counter_handle` identically — there is no
   separate agent code path.

## Build and run

From your project directory:

```sh
cd my-counter
"$DAGDA/scripts/odin.sh" build . -collection:dagda="$DAGDA" -out:my-counter
```

Still in `my-counter`, build the agent client once. The source
is given as an absolute path inside the checkout, so this also
works when the checkout has no `build/` directory yet:

```sh
mkdir -p "$DAGDA/build"
"$DAGDA/scripts/odin.sh" build "$DAGDA/examples/dagda-client" -collection:dagda="$DAGDA" -out:"$DAGDA/build/dagda-client"
CLIENT="$DAGDA/build/dagda-client"
echo "CLIENT=$CLIENT"
```

Start your counter on a socket in a fresh private directory
(terminal 1):

```sh
SOCK_DIR=$(mktemp -d /tmp/my-counter.XXXXXX)
SOCK=$SOCK_DIR/counter.sock
echo "SOCK=$SOCK"
./my-counter --socket "$SOCK"
```

Click **Increment** once in the window. In terminal 2 — a fresh
shell that needs nothing else — paste both printed assignments
(the `SOCK=...` line from terminal 1 and the `CLIENT=...` line
from the build step), then inspect the count — it reads `1`:

```sh
SOCK=/tmp/my-counter.AbCdEf/counter.sock   # paste your line
CLIENT=/path/to/dagda/build/dagda-client   # paste your line
"$CLIENT" "$SOCK" inspect counter.value
# {"ok":true,"elements":[{"id":1,"role":"counter.value","kind":"label","text":"1",...}]}
```

Now let the agent press the same button. First discover its
ID and bounds by role:

```sh
"$CLIENT" "$SOCK" inspect counter.increment
# {"ok":true,"elements":[{"id":2,"role":"counter.increment","kind":"button","text":"Increment","bounds":{"x":16,"y":64,"width":328,"height":40},...}]}
```

Before invoking, the agent can ask what a pointer at a point
would hit, without changing anything. Calculate the centre
from the returned bounds — centre = (x + width ÷ 2,
y + height ÷ 2). For the default 360×180 window above that is
(16 + 164, 64 + 20) = `180 84`:

```sh
"$CLIENT" "$SOCK" hit-test 180 84
# {"ok":true,"id":2}
"$CLIENT" "$SOCK" inspect counter.value   # still 1: hit-test changed nothing
```

`hit-test` takes the same logical window coordinates that
`inspect` reports as `bounds`, returns the topmost element's
stable ID (or `null` for a miss), and never touches the app.
Always derive the point from the live bounds rather than
copying an example: in a narrower 160×180 window the centre
is `80 84` (which hits ID 2), while `180 84` falls outside
and returns `null`.

Now invoke the discovered ID, and inspect again — the count
reads `2`:

```sh
"$CLIENT" "$SOCK" invoke 2 activate
"$CLIENT" "$SOCK" inspect counter.value
# {"ok":true,"elements":[{"id":1,"role":"counter.value","kind":"label","text":"2",...}]}
```

Close the window when you are done; it removes its own socket
file, and `rmdir "$SOCK_DIR"` in terminal 1 cleans up.

## On Windows (PowerShell)

The same counter, from a fresh checkout in PowerShell. This
is a developer preview: it is exercised on a Windows x64 CI
runner with the dummy SDL driver, not yet a signed desktop
release.

First, get the tools this section needs. The MSVC C++
tools come from Visual Studio 2022 (or the free Build Tools
for Visual Studio 2022) with the *Desktop development with
C++* workload selected in the installer; `vswhere` and the
`vcvars64.bat` environment below come with it. SDL3 and
FreeType come from vcpkg — if `C:\vcpkg` does not exist yet,
clone it once. In a PowerShell terminal, from wherever you
keep checkouts:

```powershell
git clone https://github.com/microsoft/vcpkg C:\vcpkg
C:\vcpkg\bootstrap-vcpkg.bat   # builds vcpkg.exe itself; skip this line if C:\vcpkg already has one
C:\vcpkg\vcpkg.exe install sdl3:x64-windows freetype:x64-windows
git clone https://github.com/dagda-framework/dagda.git
Set-Location dagda
$env:DAGDA = $PWD.Path
pwsh -File scripts/setup-odin.ps1   # installs the pinned Windows x64 Odin compiler from dagda.lock
& .\scripts\odin.ps1 version
```

Make the vcpkg import libraries findable at link time and
its runtime DLLs findable when the counter starts. Set these
in each PowerShell terminal that builds or runs the app
(they are per-terminal, so terminal 2 below needs the `PATH`
line too if it starts executables directly):

```powershell
$env:LIB = "C:\vcpkg\installed\x64-windows\lib;$env:LIB"
$env:INCLUDE = "C:\vcpkg\installed\x64-windows\include;$env:INCLUDE"
$env:PATH = "C:\vcpkg\installed\x64-windows\bin;$env:PATH"
```

Save the guide's `main.odin` (in [The app](#the-app) above)
as `my-counter\main.odin` in a project directory of your own
— for this walkthrough, a sibling of the checkout — and
build the counter and the client. Stay in the project
directory for the build:

```powershell
Set-Location ..           # back beside the dagda checkout
New-Item -ItemType Directory my-counter -Force | Out-Null
Set-Location my-counter   # your working directory for the build
# save the guide's main.odin (from "The app" above) here as main.odin now
& "$env:DAGDA\scripts\odin.ps1" build . "-collection:dagda=$env:DAGDA" "-out:my-counter.exe"
New-Item -ItemType Directory "$env:DAGDA\build" -Force | Out-Null
& "$env:DAGDA\scripts\odin.ps1" build "$env:DAGDA\examples\dagda-client" "-collection:dagda=$env:DAGDA" "-out:$env:DAGDA\build\dagda-client.exe"
$CLIENT = "$env:DAGDA\build\dagda-client.exe"
Write-Host "`$CLIENT = '$CLIENT'"
```

Start the counter on a socket in a fresh private directory
(terminal 1, still in `my-counter`):

```powershell
$SOCK_DIR = Join-Path $env:TEMP ("my-counter-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory $SOCK_DIR | Out-Null
$SOCK = Join-Path $SOCK_DIR "counter.sock"
Write-Host "`$SOCK = '$SOCK'"
.\my-counter.exe --socket "$SOCK"
```

The window prints `Listening <that path>`. Click
**Increment** once in the window with the mouse. In
terminal 2 — a second PowerShell window that needs nothing
else — paste both printed assignments (the `$SOCK = '...'`
line from terminal 1, with your directory name, and the
`$CLIENT = '...'` line from the build step), then discover the
button, invoke it from the separate client, and inspect the
count, which reads `2` (one native click, one invocation):

```powershell
$SOCK = "C:\Users\you\AppData\Local\Temp\my-counter-0123abcd\counter.sock"   # paste your SOCK line
$CLIENT = "C:\path\to\dagda\build\dagda-client.exe"                          # paste your CLIENT line
& $CLIENT $SOCK inspect counter.increment
# {"ok":true,"elements":[{"id":2,"role":"counter.increment","kind":"button","text":"Increment",...}]}
& $CLIENT $SOCK invoke 2 activate
& $CLIENT $SOCK inspect counter.value
# {"ok":true,"elements":[{"id":1,"role":"counter.value","kind":"label","text":"2",...}]}
```

Close the counter window when you are done; it removes its
own socket file, and removing the now-empty private
directory in terminal 1 finishes the cleanup:

```powershell
Remove-Item $SOCK_DIR
```

## Where to go next

- The in-repo version of this app, with its acceptance test, is
  [examples/counter](../examples/counter/).
- A shared editable headline lives in
  [examples/shared-text](../examples/shared-text/), and the
  headless advertised-edit workflow in
  [examples/advertised-edit-app](../examples/advertised-edit-app/).
- For an editable field that accepts hard line breaks, see
  [Editable multiline text](multiline-text.md).
- For fixed-aspect canvas layouts, advertised edits, and IME
  text editing, see the examples under `examples/` and the
  framework packages under `dagda/` in the checkout.

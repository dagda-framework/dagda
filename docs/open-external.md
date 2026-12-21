# Opening links, files and folders

A Dagda app can hand a link, a file or a folder to the operating system, the
way a person would by double-clicking it, and can show a file selected in the
system's file manager (#433).

```odin
sdlhost.open_url("https://example.com/help")           // default browser
sdlhost.open_url("mailto:support@example.com")         // default mail app
sdlhost.open_path("/home/me/Documents/report.pdf")      // default app for the file
sdlhost.open_path("/home/me/Documents")                 // folder in the file manager
sdlhost.reveal_in_file_manager("/home/me/Documents/report.pdf") // folder, file selected
```

See [examples/open-external/main.odin](../examples/open-external/main.odin)
for a working app with three buttons and a status line.

## What each system uses

| | Links (`open_url`) | Files and folders (`open_path`) | Show in folder (`reveal_in_file_manager`) |
|---|---|---|---|
| Linux | `xdg-open` | `xdg-open` | `org.freedesktop.FileManager1.ShowItems` over D-Bus, else opens the folder |
| Linux in Flatpak or Snap, or without `xdg-open` | XDG portal `OpenURI` | XDG portal `OpenFile` | as above |
| macOS | `NSWorkspace openURL:` | `NSWorkspace openURL:` | `NSWorkspace activateFileViewerSelectingURLs:` |
| Windows | `ShellExecuteW` | `ShellExecuteW` | `SHOpenFolderAndSelectItems` |

No shell is involved. The target reaches the system as a single argument, so
names with spaces, quotes, `;`, `$(...)` or accents work, and nothing in a
name can run as a command. On Linux, `xdg-open` is looked up only in the
`PATH` folders, never in the current folder.

`ShowItems` is implemented by Nautilus, Thunar, Dolphin, Nemo and others.
When no file manager answers, `reveal_in_file_manager` opens the containing
folder instead.

## Links from other people

`open_url` accepts only `https`, `http` and `mailto` links unless you pass
your own list:

```odin
schemes := []string{"https", "zoommtg"}
sdlhost.open_url(link, schemes)
```

Keep this list short when the link comes from someone else, such as a
message, a document or a web page. Handing an arbitrary link to the system
is how a link can run a program: a `file:` URL to an executable, or a
Windows protocol handler such as `ms-msdt:` or `search-ms:`. A URL with a
space or a control character is refused; percent-encode it first.

`open_path` and `reveal_in_file_manager` are for paths your app chose. The
path must be absolute and must exist. On Windows, `open_path` on a program
runs it, as a double-click would, so never pass it a path taken from a link
or a message.

## Threads and results

All three procs can be called from any thread, including the host thread
inside `handle`. They check the argument and return `false` at once if it is
refused. Otherwise they pass the request to a short-lived worker thread and
return `true` without waiting.

To learn whether the system opened it, pass a callback. It runs on that
worker thread, so record the result under your own lock and ask for a
rebuild, as in [examples/worker-rebuild](../examples/worker-rebuild/):

```odin
open_done :: proc(user_data: rawptr, ok: bool) {
	s := (^State)(user_data)
	sync.mutex_guard(&s.mu)
	s.open_failed = !ok
	sdlhost.request_rebuild(s.rebuild)
}

sdlhost.open_url(url, nil, open_done, &state)
```

`ok` is `false` when the system reported that it could not open the target,
for example when no app handles that kind of file. It is `true` once the
system has accepted the request. On Linux, some desktops keep `xdg-open`
running until the app it started closes (Omarchy does this for its terminal
editor), so an `xdg-open` still running after three seconds counts as
success and the callback runs then.

## Testing without opening anything

Set `DAGDA_TEST_OPENER` to the path of a program, and every request runs that
program instead, with the arguments `url`, `path` or `reveal` and then the
target. The callback receives `true` when it exits with status 0.
[examples/open-external/tests/e2e_open_external.py](../examples/open-external/tests/e2e_open_external.py)
uses a small recorder program to check that targets arrive unchanged, and on
Linux checks the real D-Bus calls against fake portal and file manager
services on a private session bus.

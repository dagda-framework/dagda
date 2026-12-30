# Showing PDF pages in a Dagda window

Dagda's opt-in `dagda/pdf` package opens a PDF, caches its page count and page
sizes, and renders pages to RGBA8 bitmaps in an isolated helper process
(`dagda-pdf-render`). Apps that do not import `dagda/pdf` carry no PDF code,
no helper binary, and no PDFium notices.

## Why out of process

PDFium runs only inside `dagda-pdf-render`, connected to the app over
length-prefixed stdin/stdout pipes (`dagda/pdf/proto`). A damaged or hostile
PDF that crashes, exhausts memory, or stalls inside PDFium kills only the
helper. The app stays responsive, receives a typed `pdf.Error`, and spawns a
fresh helper on the next request.

## Setup

PDFium binaries from `bblanchon/pdfium-binaries` are pinned by platform and
SHA-256 in `dagda-pdf.lock` (separate from the compiler pin in `dagda.lock`).
Install the pinned library into `.tools/pdfium-<version>/`:

```sh
# Linux / macOS
bash scripts/setup-pdfium.sh
```

```powershell
# Windows
./scripts/setup-pdfium.ps1
```

### Helper discovery

On first use (`pdf.open`), `dagda/pdf` locates the helper in this order:

1. `dagda-pdf-render` (`dagda-pdf-render.exe` on Windows) next to the app's
   own executable (the layout produced by `dagda-package --with-pdf`).
2. The `DAGDA_PDF_RENDER` environment variable (for development and tests).

If neither exists, `pdf.open` delivers `.Helper_Missing` to its callback
instead of crashing.

## Public API (`dagda/pdf`)

```odin
import "dagda:dagda"
import "dagda:dagda/pdf"
import "dagda:dagda/sdlhost"

Doc        :: distinct u64
Request_Id :: distinct u64
Error      :: proto.Error

Open_Callback   :: #type proc(doc: Doc, err: Error, user: rawptr)
Render_Callback :: #type proc(req: Request_Id, width, height: u32, rgba: []u8, err: Error, user: rawptr)

open           :: proc(path: string, done: Open_Callback, user: rawptr) -> Request_Id
page_count     :: proc(d: Doc) -> int
page_size      :: proc(d: Doc, page: int) -> dagda.Size
render         :: proc(d: Doc, page: int, scale: f32, done: Render_Callback, user: rawptr) -> Request_Id
cancel         :: proc(r: Request_Id)
close          :: proc(d: Doc)
shutdown       :: proc()
free_pixels    :: proc(rgba: []u8)
set_timeout_ms :: proc(ms: u64)
set_max_pixels :: proc(max_pixels: u64)
```

### Threading and worker-pool fairness

- Follow the host-thread rule in `AGENTS.md`: call every `dagda/pdf` procedure
  from the host thread only. `Open_Callback` and `Render_Callback` always run
  on the host thread.
- Call `open` and `render` from `on_ready` or later (while a Dagda window is
  active). Both return `0` if called before the window is ready, during
  shutdown, or on allocation failure; when `0` is returned, `done` will not be
  called.
- `open` and `render` never block the UI thread. They execute through
  `sdlhost.submit_task` / `sdlhost.cancel_task`.
- `open` fetches document metadata (`Opened` + `Page_Info`) in one serialized
  round-trip, so `page_count` and `page_size` (in PDF points, 1/72 inch) read
  cached host-thread state with no IPC.
- Because PDFium is single-threaded, `dagda/pdf` serializes pipe access behind
  an internal FIFO queue and keeps **at most one PDF task in `sdlhost`'s
  shared task pool at a time**. A slow page render (up to the timeout) never
  starves other background tasks in the app.
- Cancelling a queued request with `pdf.cancel(req)` drops it before it ever
  reaches the helper. Cancelling an in-flight request soft-cancels it: the
  helper finishes cleanly within its deadline without being killed or losing
  open documents, and its result is dropped and freed automatically.
- `pdf.shutdown()` (and window/pool teardown) aborts in-flight helper pipe I/O
  promptly instead of waiting out the 10 s timeout.
- On POSIX, `dagda/pdf` suppresses `SIGPIPE` without altering the process-wide
  signal disposition (`F_SETNOSIGPIPE` on macOS; worker-thread-local blocking
  on Linux), so child processes launched by the app inherit the normal
  `SIGPIPE` default.
- Call `pdf.shutdown()` before `sdlhost.run` returns (for example, in
  `on_close_request`) to stop and reap the helper process and release cached
  metadata.

### Displaying rendered pages

Rendered pages use Dagda's existing `sdlhost.Image_Source` path:

1. Pass `zoom * window_scale` as `scale` (pixels per PDF point) to `pdf.render`.
2. In `Render_Callback`, when `err == .None`, you own `rgba` (tightly packed
   RGBA8 of length `width * height * 4`).
3. Publish it in `App.images` with `format = .RGBA`, `scale = window_scale`,
   and a **new** `Image_Source.id` per render (asset IDs name immutable pixels;
   removing the old ID from `App.images` evicts its GPU texture on the next
   rebuild).
4. Release superseded or closed pixel buffers with `pdf.free_pixels(rgba)`.
5. On zoom, cancel pending renders for the old zoom level, keep the previous
   page textures scaled on screen until fresh renders finish, and schedule new
   renders only for currently visible pages.

See [examples/pdf-view/main.odin](../examples/pdf-view/main.odin) for a
complete viewer implementing scrolling, zoom buttons, `Ctrl/Cmd +`, `-`, `0`,
and error presentation.

## Safety limits and recovery

Both `dagda/pdf` and the helper enforce the shared limits in
`dagda/pdf/proto`:

| Limit | Default |
| --- | --- |
| Input file size (`DEFAULT_MAX_FILE_BYTES`) | 256 MiB |
| Pages per document (`DEFAULT_MAX_PAGES`) | 10,000 |
| Rendered pixels per page (`DEFAULT_MAX_PIXELS`) | 64 MP (`set_max_pixels`) |
| Max rendered width or height (`DEFAULT_MAX_AXIS_PX`) | 16,384 px |
| Wire frame payload (`MAX_FRAME_PAYLOAD`) | 256 MiB + 16 B |
| Per-request timeout (`DEFAULT_RENDER_TIMEOUT_MS`) | 10,000 ms (`set_timeout_ms` or `DAGDA_PDF_TIMEOUT_MS`) |

Every byte from the helper is treated as untrusted. `width * height * 4` and
frame lengths are verified before allocating pixel buffers. Before reusing a
helper process, `dagda/pdf` checks that it is still alive; if it exited while
idle, timed out, or produced any protocol decode error (truncation, oversized
frame, unknown frame kind, mismatched request ID, or unexpected EOF),
`dagda/pdf` kills and reaps the helper process, reports `.Timed_Out` or
`.Helper_Crashed` for the failed request, and transparently spawns a fresh
helper (reopening any previously opened `Doc` on demand) on the next `open` or
`render`.

## Error codes

| Code | Meaning |
| --- | --- |
| `Not_Found` | Input file does not exist, cannot be opened, or page index is out of range |
| `Not_A_Pdf` | File is not a valid PDF document |
| `Damaged` | PDF structure is corrupt or unreadable |
| `Password_Required` | PDF is encrypted and requires a password |
| `Unsupported` | Feature is not supported |
| `Too_Large` | File size, page count, or rendered bitmap exceeds limits |
| `Timed_Out` | Helper did not reply within the timeout (helper killed) |
| `Helper_Crashed` | Helper exited unexpectedly or sent a malformed frame (helper killed) |
| `Helper_Missing` | `dagda-pdf-render` was not found next to the app or via `DAGDA_PDF_RENDER` |

## Packaging (`--with-pdf`)

Pass `--with-pdf` to `scripts/dagda-package.py` to bundle the PDF renderer:

```sh
python3 scripts/dagda-package.py linux   --manifest app/package.json --binary build/app --with-pdf
python3 scripts/dagda-package.py macos   --manifest app/package.json --binary build/app --with-pdf
python  scripts/dagda-package.py windows --manifest app/package.json --binary build/app.exe --dll-dir C:/vcpkg/installed/x64-windows/bin --with-pdf
```

Optional overrides: `--pdf-helper <path>` (prebuilt helper executable) and
`--pdfium-dir <dir>` (default: `.tools/pdfium-<version>/` from
`dagda-pdf.lock`).

What `--with-pdf` stages in every format:

- **Linux (prefix `.tar.gz` and AppImage):** `dagda-pdf-render` and
  `libpdfium.so` in `lib/<id>/` with `$ORIGIN` RPATH, plus PDFium notices in
  `share/doc/<id>/licenses/` and `THIRD-PARTY.txt`.
- **macOS (`.app` and `.dmg`):** `dagda-pdf-render` and `libpdfium.dylib` in
  `Contents/MacOS/` (rewritten to `@executable_path`, both signed before the
  outer `.app` bundle, with hardened runtime when signing with a Developer ID),
  plus PDFium notices in `Contents/Resources/licenses/` and `THIRD-PARTY.txt`.
- **Windows (folder, `.zip`, and `setup.exe`):** `dagda-pdf-render.exe` and
  `pdfium.dll` in the app folder (signed alongside the app when a signing
  certificate/command is configured, and tracked in `install.json`), plus
  PDFium notices in `licenses/` and `THIRD-PARTY.txt`.

Apps packaged **without** `--with-pdf` contain no helper, no PDFium binary,
and no PDFium license notices.

## Licence and notices

PDFium is licensed under the BSD-3-Clause licence with Apache-2.0 and other
permissive third-party components, and the prebuilt archives from
`bblanchon/pdfium-binaries` are MIT-licensed. All required notices live under
`LICENSES/pdfium/` (separate from the top-level `LICENSES/` directory so they
are bundled only when `--with-pdf` is passed):

- `LICENSES/pdfium/pdfium-BSD-3-Clause.txt`
- `LICENSES/pdfium/pdfium-binaries-MIT.txt`
- `LICENSES/pdfium/THIRD-PARTY-NOTICES.txt`

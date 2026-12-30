# Upgrading

Changes between releases that can stop an existing app from compiling or
change what it receives. Each section says what changed, how to fix your
code and how to check the fix.

## v0.31.0: request_focus from a builder

- **What changed:** `sdlhost.request_focus` called from a view or canvas
  builder used to check its target against the previous frame, so it was
  refused for an element that first appears in that build, and for every
  element on the first build, although the docs said builders were
  supported. It now accepts the request (unless an IME composition or a
  menu, popup, command palette, KeyTips or file dialog is open) and checks
  the target against the new frame at the end of the same rebuild, as the
  docs describe. Calls from `App.handle`, `App.on_action`, `App.on_key` and
  other callbacks are unchanged.
- **Fix:** nothing, unless you worked around the refusal. If you
  deferred the call to a later callback or a timer, or used
  `request_text_focus` instead for a field, you can call `request_focus`
  from the builder again. If you read its return value in a builder,
  `true` now means "queued"; a target the new frame refuses (hidden,
  disabled, outside the open modal) leaves focus where it is.
- **Check:** call `request_focus` from the builder for a control that
  appears in that build, for example on the first build; it has keyboard
  focus once the frame is shown.

## v0.31.0: Escape and Return from a field in a modal dialog

- **What changed:** while a text field inside an open modal (a `Modal`
  focus scope, which `controls.dialog_begin` declares by default) has
  focus, unmodified Escape, and unmodified Return or keypad Enter in a
  single-line field, are no longer swallowed by the field (#519). With no
  IME composition, text drag or `key_contexts` binding on the field taking
  them first, they go on to your key bindings and `App.on_key`, as they do
  from a focused button in the dialog. `controls.key` turns them into the
  dialog's cancel (`.Dismissed`) and default (`.Pressed`) events, so a
  controls dialog now closes on Escape, and submits on Return, from its
  fields. Multiline fields keep Return; fields outside a modal keep both.
- **Fix:** nothing, if your dialog's `on_key` calls `controls.key` and
  handles its events. If you bound `escape` or `enter` to the dialog's
  fields with `key_contexts` to get this, you can drop those bindings; they
  still win if you keep them. If your `on_key` acts on `.Escape` or
  `.Enter` and must not while a dialog field has focus, check
  `sdlhost.current_focused_button().focused` there. To open a dialog with
  the caret in a field, use the new `controls.dialog_member(ui, &d, id,
  initial = true)` (#518).
- **Check:** open the dialog, click into a field, press Escape: the
  dialog closes as if Cancel were clicked. Type a composition with an IME
  and press Escape: only the composition is cancelled.

## v0.31.0: file dialogs in a --script run are automated

- **What changed:** an app run with `--script` (a JSON script or a
  `.dtest`) now starts its file dialogs in automated mode, in every window
  (#520). An Open or Save request waits for a driver `dialog-answer`, or
  the new `.dtest` steps `answer dialog`, `cancel dialog` and
  `answer dialog error`, instead of showing a native panel the script
  cannot answer. Runs without `--script` are unchanged. A driver step with
  `"timeout_ms"` now repeats its request until the reply matches, and must
  be read-only.
- **Fix:** nothing, if your scripts already sent `dialog-mode` with
  `automated:true` first; that step is now redundant. A script that needs
  the native panel sends `{"op":"dialog-mode","automated":false}` first.
  Remove `"timeout_ms"` from any driver step that changes the app.
- **Check:** run your scripts with `--script`; a step that opens a file
  dialog reports `"automated":true` from `{"op":"dialog"}`, and no native
  panel appears.

## v0.30.0: driver replies no longer wait for a frame

- **What changed:** with vsync on, the host holds back a present that
  comes less than one refresh interval after the last one, and keeps
  answering events and driver requests until the interval is up. The
  frame is drawn at once, so `inspect`, `tree` and `window-info` report
  the new state straight after an `invoke`, but the reply to a read can
  now arrive before that frame is presented. An idle app also answers
  its driver socket at once instead of on a 16 ms poll (POSIX; Windows
  still polls).
- **Fix:** a test that counts presents (an `on_present` callback, or a
  screenshot of the window) after a driver read must wait for the present
  itself, for example by polling its count with a timeout, instead of
  treating the read's reply as proof that the frame was presented.
- **Check:** run the test several times; it passes without depending on
  how quickly the reply comes back.

## v0.30.0: Inno Setup is removed

- **What changed:**
  - `dagda-package.py windows` builds only the Dagda installer. The Inno
    Setup backend that v0.29.0 deprecated is gone: `--installer inno`,
    `--iscc` and `--require-installer` stop the run with an error that
    says which flag to drop. `--installer dagda` still runs.
  - `scripts/dagda_package/windows.package()` no longer takes
    `installer_kind`, `iscc` or `require_installer`, and `inno_script`,
    `find_iscc` and `owned_file_list` are gone.
  - The portable `.zip` no longer holds `.dagda-installed-files`. Only
    `setup.exe` installs it, so `dagda/update` reports an unzipped copy as
    portable (`Not_Installable`), as [updates.md](updates.md#install)
    describes.
  - On Windows, `dagda/update` installs only a Dagda `setup.exe`. Any other
    installer fails with `Install_Failed`; the PowerShell helper that ran
    Inno installers is gone.
- **Fix:** drop `--installer inno` and any `--iscc` (and
  `--require-installer`) from your build scripts. Nothing else: your
  users' existing Inno installs are taken over on their next install or
  update ([installer.md](installer.md#taking-over-an-inno-setup-install)).
- **Check:** your packaging script runs with no `dagda-package: error:`
  line and writes `...-setup.exe`, with no Inno Setup installed. Apps &
  features on a machine that had the Inno install lists the app once, and
  its folder holds `uninstall.exe`, not `unins000.exe`.

## v0.30.0: letter spacing in rich text

- **What changed:** `dagda.Text_Style` has a new last field,
  `letter_spacing: Maybe(f32)` (#323): points added after every grapheme
  cluster of a span, negative to tighten. It takes part in measuring,
  wrapping, hit-testing, the caret, selection and IME composition, like
  `font_size` ([Letter spacing](styled-text.md#letter-spacing-323)).
  Strikethrough (`Text_Style.strikethrough`, #342) is unchanged.
- **Fix:** nothing needed; existing spans leave the field `nil` and lay
  out as before. Use `letter_spacing` on a span to space or tighten its
  letters.
- **Check:** build with the pinned compiler and compare `--snap` PNGs and
  `--tree` JSON of your text views before and after the upgrade; without
  `letter_spacing` they are byte-identical.

## v0.30.0: justify, line spacing and paragraph spacing

- **What changed:** paragraph settings for rich text (#323,
  [styled-text.md](styled-text.md#justify-line-spacing-and-paragraph-spacing-323)):
  - `dagda.Label_H_Align` has a new last value, `.Justify`.
  - `sdlhost.App` has a new last field, `paragraph_spacings:
    []dagda.Paragraph_Spacing` (line spacing as a multiple, space before
    and after in points), resolved into a new last `dagda.Frame` field,
    `paragraph_spacings`.
  - `measure_styled_text` and `measure_styled_text_with_font` take a new
    last parameter, `spacings`, and `sdlhost.Render_Png_Tables` a new last
    field, `paragraph_spacings`.
- **Fix:** an exhaustive `switch` on `Label_H_Align` in your code no
  longer compiles ("Unhandled switch case: Justify"): add a `.Justify`
  case (treat it like `.Left` if you draw text yourself). Nothing else is
  needed; use `.Justify` and `App.paragraph_spacings` to justify text and
  space lines and paragraphs.
- **Check:** build with the pinned compiler, then compare `--snap` PNGs and
  `--tree` JSON of your text views before and after the upgrade; without
  `.Justify` or spacing entries they are byte-identical.

## v0.30.0: bottom-anchored labels and anchored editable fields

- **What changed:** vertical anchoring for rich text (#323,
  [styled-text.md](styled-text.md#vertical-anchoring-323)):
  - `dagda.Label_V_Align` has a new last value, `.Bottom`, for labels.
  - `dagda.Field_Style` has a new last field, `valign:
    Maybe(Label_V_Align)`, which anchors an editable rich-text field's
    text at its top (nil), middle or bottom.
  - Driver `inspect` and `tree` may report `"valign":"bottom"` in a
    label's `"style"` and `"valign"` in a field's `"field_style"`.
- **Fix:** an exhaustive `switch` on `Label_V_Align` in your code no
  longer compiles ("Unhandled switch case: Bottom"): add a `.Bottom`
  case. Nothing else is needed; use `.Bottom` and `Field_Style.valign`
  to anchor text.
- **Check:** build with the pinned compiler, then compare `--snap` PNGs and
  `--tree` JSON of your text views before and after the upgrade; without
  `.Bottom` or `Field_Style.valign` they are byte-identical.

## v0.29.0: Odin dev-2026-12a

- **What changed:**
  - `dagda.lock` pins Odin `dev-2026-12a` (reported as
    `dev-2026-12-nightly:0cb00f8`), and `scripts/odin.sh` and
    `scripts/odin.ps1` run `.tools/odin-dev-2026-12a`. The release has a
    new `odin` calling convention, so objects and libraries built with
    `dev-2026-12` do not link with code built by the new compiler.
  - Returning a struct by value copies it. The new compiler warns when a
    proc returns a struct that holds a pointer into itself, such as an
    `sdlhost.Host` after `host_rebuild_frame`: the copy still points into
    the returned-from stack frame. Dagda's own test helpers now
    initialise a `^Host` in place.
  - Dagda's Windows COM objects (UI Automation providers, toasts, the
    spell checker, shortcuts) declare their methods `proc "com"`, as the
    release requires. Every one returns `HRESULT` or `ULONG`, so the
    calls behave as before.
- **Fix:** run `bash scripts/setup-odin.sh` (`scripts/setup-odin.ps1` on
  Windows) in your Dagda checkout and rebuild your app with
  `./scripts/odin.sh`, discarding any objects or static libraries built
  by the old compiler. If the compiler warns `It is unsafe to return 'x'
  from a procedure`, initialise `x` through a pointer parameter instead
  of returning it. An Odin implementation of a COM interface declares
  its methods `proc "com"`. Also check the release's other breaking
  changes against your code: casting a constant `bit_set` to a number,
  `cast` applied to a one-argument `#load`, `png.save` and Deflate's new
  parameters before `allocator`, and `vendor:kb_text_shape`.
- **Check:** `./scripts/odin.sh version` prints
  `dev-2026-12-nightly:0cb00f8`, and your app builds with no
  `It is unsafe to return` or `may keep a reference to the stack memory`
  warnings.

## v0.29.0: the app hears KeyTip level changes

- **What changed:**
  - `sdlhost.App` gains `on_key_tip_level` (appended last). Set, it is
    called on the host thread with a `Key_Tip_Level_Event` (`from`, `to`,
    `reason`) each time the shown KeyTip level changes: KeyTip mode
    starting, a tip with `opens` opening a level, `Escape` or `Backspace`
    stepping back, and every way KeyTip mode ends (a tip without `opens`,
    `Escape` at level 0, another `Alt` tap, a click, focus loss, the
    command palette). `KEY_TIP_LEVEL_NONE` (-1) stands for KeyTip mode off.
    Returning true rebuilds.
  - `sdlhost.key_tip_level()` reports the shown level from a builder,
    handler or callback.
  - With the callback set, `hint-type --step back` and `--step cancel`
    rebuild inside the op when it asks, so the reply and the next command
    see the frame it leaves.
  - `examples/keytip-levels` closes its Shapes list when the list's level
    is left. Its status label reads `shapes closed by escape` or
    `shapes closed by leaving` after that.
- **Fix:** nothing. An app without the callback behaves as in v0.28.0.
  An app that drew something for a level (a collapsed group's list) and
  closed it from its own key handling can close it in `on_key_tip_level`
  instead, when `ev.from` is that level.
- **Check:** `python3 examples/keytip-levels/tests/e2e_keytip_levels.py`
  passes: the Shapes list leaves the frame on `Escape`, a click, another
  `Alt` and `hint-type --step back|cancel`.

## v0.29.0: typing with no field focused

- **What changed:**
  - `sdlhost.App` gains `on_unfocused_text` (appended last), with the new
    types `Unfocused_Text` and `Unfocused_Text_Handler`. An app that sets it
    hears text typed while no field has text focus. If it focuses a field
    in response, that field gets the text as typing, or the input method
    composition continues there ([type-to-edit.md](type-to-edit.md)).
  - An app that sets it keeps native text input on while nothing is
    focused, so an input method that is switched on takes letters typed
    with nothing focused. Apps that leave it nil behave as before.
  - A field that takes focus while native text input is already on no
    longer restarts it.
- **Fix:** nothing. To start editing a selected cell or shape from the
  first typed character, set `on_unfocused_text`.
- **Check:** `SDL_VIDEODRIVER=dummy python3
  examples/grid-inspector/tests/e2e_grid_inspector.py` passes: typing with
  the grid focused edits the active cell.

## v0.29.0: the Dagda installer is the Windows default

- **What changed:**
  - `dagda-package.py windows` builds `setup.exe` with the Dagda installer
    unless told otherwise: `--installer` defaults to `dagda`, not `inno`.
    The file name, install folder, registry entries and Start menu entry
    are the same. Inno Setup is no longer needed to package.
  - `--installer inno` still works and prints one deprecation line on
    stderr. It is removed in the next release, with `--iscc` and the Inno
    meaning of `--require-installer`.
  - `--iscc` without `--installer inno` is ignored, with a note on stderr.
    `--require-installer` does nothing for the Dagda installer, which is
    either built or fails the packaging run.
  - `scripts/dagda_package/windows.package()` defaults to
    `installer_kind="dagda"`.
- **Fix:** nothing, unless your release depends on Inno Setup. Your
  users' Inno installs are taken over by the next update or by running the
  new `setup.exe` ([installer.md](installer.md#taking-over-an-inno-setup-install)).
  If a script runs the installer, `/VERYSILENT`, `/SUPPRESSMSGBOXES`,
  `/NORESTART`, `/DIR=` and `/LOG=` still work; an Inno `/TASKS=`,
  `/COMPONENTS=` or other flag is refused with exit code 5. To keep Inno
  for one more release, add `--installer inno`.
- **Check:** packaging prints `wrote ...-setup.exe (N bytes compressed)`
  and no `ISCC` line, and `dist\staging\uninstall.exe` exists. After
  installing, Apps & features lists the app once and its folder holds
  `uninstall.exe`, not `unins000.exe`.

## v0.28.0: missing inline images and alt text

- **What changed:**
  - `dagda.Inline_Image` gains `alt` (appended last) and
    `Resolved_Inline_Image` gains `missing`.
  - An inline image whose `image_id` names no image, or whose image
    failed to decode, draws the bundled image icon in the text colour
    instead of leaving an empty gap. Driver
    `inspect` and `tree` add `"alt"` and `"missing":true` to such runs.
  - The markdown view declares every inline image, resolved or not, with
    its alt text; an unresolved one has `image_id` 0 and shows the icon
    instead of the font's empty box for U+FFFC. Snapshots of documents
    with unresolved inline images change.
  - `sdlhost.Accessibility_Role` gains `Image` (appended last). An inline
    image with `alt` is a child image node of its label for screen readers
    (`AXImage`, `ATSPI_ROLE_IMAGE`, UIA Image), named by its alt; one
    without `alt` is decorative and has no node. A `switch` over
    `Accessibility_Role` without `#partial` needs an `.Image` case.
- **Fix:** nothing. To label your own inline images, set `alt`.
- **Check:** `python3 examples/markdown-view/tests/e2e_markdown_view.py`
  passes; its tree reports `"alt":"build chart","missing":true`.
  `python3 examples/markdown-view/tests/atspi_inline_images_test.py` finds
  the three images on the AT-SPI bus by their alt text.

## v0.28.0: Windows updates run the Dagda installer directly

- **What changed:**
  - When the update is a Dagda `setup.exe` (`dagda-package.py windows
    --installer dagda`), `dagda/update` starts it directly with
    `--silent --wait-pid --cleanup-dir --log` (and `--relaunch
    --relaunch-args` with relaunch), with no PowerShell. The relaunched
    app gets the same arguments (`Config.relaunch_args`, or the app's
    own), as on macOS and Linux; before, Windows started it without
    arguments. The installer log is `%TEMP%\<app>-update.log`. An Inno
    Setup `setup.exe` still goes through the PowerShell helper until
    Inno support is removed (#429).
  - A Dagda `setup.exe` takes over a per-user Inno Setup install of the
    same app: same folder, and Inno's `unins000.exe`, `unins000.dat` and
    `Uninstall\<app_id>_is1` key are removed after a successful install.
    Over a machine-wide (HKLM) Inno install it installs a separate
    per-user copy and says so.
  - The setup stub accepts `--cleanup-dir <folder>` and
    `--relaunch-args <command line>`. `installer.Apply_Options` gains
    `relaunch_args`, `installer.Installed_State` gains `inno`,
    `installer.Plan` gains `inno_takeover`, `after_success_files`,
    `after_success_reg_ops` and `machine_wide_copy`, and
    `installer.Description` gains `inno_takeover` and
    `machine_wide_copy`. All are appended, so existing literals compile.
- **Fix:** nothing in app code. If the relaunched app must not see an
  argument it was started with, set `Config.relaunch_args` to the
  arguments it should get. To move an app off Inno Setup, package it with `--installer dagda`;
  installed copies are taken over by the next update.
- **Check:** after an update on Windows, `%TEMP%\<app>-update.log` ends
  with `Install succeeded`, and Apps & features lists the app once.

## v0.27.0: Inter is the default UI font

- **What changed:**
  - Text that names no family (labels, buttons, fields, menus and other
    host chrome) draws in Inter 4.1, compiled into the app, on live and
    headless runs. Before, live runs used the platform font (SF, Segoe
    UI, fontconfig's sans-serif) and headless runs Liberation Sans.
    `--snap` output and measured widths change.
  - `Label_Style.weight` and `Button_Style.weight` draw real Medium (500)
    and Semibold (600) weights instead of the nearest of regular and bold.
  - `sdlhost.font_measure_width`, `font_draw_text` and
    `measure_text_metrics_with_font` take `weight: dagda.Font_Weight`
    where they took `bold: bool`.
  - Executables grow by about 1.8 MB (the roman and italic variable
    fonts).
- **Fix:** to keep the platform font, set `App.ui_font = .System` (or run
  with `DAGDA_UI_FONT=system`); `App.follow_desktop_font` implies it.
  Build with `-define:DAGDA_BUNDLED_FONT=false` to leave Inter out of the
  executable. Replace `bold = true` with `weight = .Bold`. Re-record
  snapshots and width expectations.
- **Check:** `dagda doctor` reports `bundled Inter`; the driver's
  `appearance` op reports `"font_path":"dagda:bundled/InterVariable.ttf"`.

## v0.27.0: the default controls theme redesign

- **What changed:**
  - `controls.Tokens` gains `text_heading`, `control_border`, `track`,
    `danger_hover`, `danger_pressed`, the `danger_subtle*` set (a tinted
    Delete), `font_heading`, `font_control`, `shadow_control`,
    `shadow_thumb` and `icon_size`. Light `surface_translucent` alpha is
    242 (was 236), so muted text over it stays at 4.5:1.
  - Standard, Primary and Danger buttons, icon buttons and the selected
    segment of `controls.segmented` sit on a soft one-point shadow. Each
    adds one shape element (`part_id(id, 9)`), so a `Ui` sized to the old
    element count can run out of room one control earlier. High contrast
    and skins with their own control surface draw no shadow.
  - Disabled buttons fade their fill, border and text instead of only the
    text. The slider's unfilled track uses `track`; switch and slider
    thumbs carry `shadow_thumb`.
  - Icons in buttons, toolbars, segments and the sidebar default to
    `icon_size` (16) when the call passes no size.
  - New: `controls.scroll_begin`/`scroll_end` (a scrolling page built
    with ordinary controls), `controls.image`, `Text_Style.Mono` and
    `controls.segmented`. Dialog titles use the `.Heading` style.
  - A skin that hid button edges by clearing `border` must clear
    `control_border` too; a skin whose `surface_sunken` draws the field
    (bevel or nine-slice) no longer gets the host's field outline on top.
  - Classic (non-overlay) scroll bars paint their thumb as a 6 pt rounded
    pill centred in the unchanged 10 pt gutter; the hit area is the same.
    `controls` palettes now give no track and a translucent `text`
    thumb (alpha 140, 3:1 over the sheet and surface; 190 while
    dragged) instead of `surface_sunken`, `border_strong` and `accent`.
  - Interaction states: a pointer press hides the keyboard focus ring until
    the next non-modifier key (focus still moves); the ring is rounded to
    the element's corners. `sdlhost.Graphic` appends `state_of`,
    `hover_fill`, `hover_stroke`, `pressed_fill` and `pressed_stroke`, so a
    control's parts answer the pointer over its hit area: the checkbox box,
    switch track and slider thumb and fill now react to hover and press.
    `Field_Editing_Colors` appends `hover_border`; `controls.text_input`
    firms its edge to `text_muted` under the pointer. Tabs get a quiet
    hover face. `tests/controls/state_specimens.py` captures every state.
  - Contrast: `Tokens` appends `thumb_border`, the slider thumb's edge
    (`#667080` in light, 5:1 on white; none in dark; `border_strong` in high
    contrast). The dark `danger_text`, `danger_hover` and `danger_pressed`
    change so text keeps 4.5:1 in every state (pressed was 3.97:1).
    `controls_test` now checks text contrast on every enabled button face,
    at rest, hovered and pressed, and that the thumb is findable.
  - A scroll area clips to its viewport, so a focus ring 3 pt outside a
    control at its edge is cut: leave 4 pt between the viewport and
    focusable content (the gallery's page area now does).
  - `tests/controls/reference_check.py` compares the default theme with
    approved screenshots in `tests/controls/references`;
    `e2e_renderer_parity.py` compares it (bundled Inter, light and dark)
    with the GPU renderer.
  - U+FFFC (the object replacement character a markdown image leaves when
    it does not load) no longer opens the system fallback fonts: Inter has
    no glyph for it, and finding one loaded every fallback face (107 MB
    against 48 MB on a long document). It stays in the text; Inter's
    .notdef draws in its place.
  - Projects made by `dagda new` build their window from `controls`
    (follows the system's light or dark scheme) with the same IDs and roles;
    `main` allocates the `App` with `new`.
  - `examples/settings-form` puts its switch on its own row and opens at
    560×560.
  - `controls-gallery` pages scroll at any size and scale instead of
    dropping controls, and the toolbar becomes a page picker below 640
    points wide.
- **Fix:** named struct literals need nothing. Positional `Tokens`
  literals need the new values. Raise a hand-sized `Ui` element capacity
  by one per shadowed button. Re-record snapshots of screens built from
  `controls`.
- **Check:** your app compiles, `dagda verify` passes, and `--snap`
  differs only in control edges, shadows, icon sizes and headings.

## v0.27.0: the host frees temp memory

- **What changed:** the SDL host now owns `context.temp_allocator` while
  it runs, and frees it. Before, nothing did, and a long-running app grew
  for as long as it ran: about 12 MB per pass through a long Markdown
  document, and about 29 KB per keystroke or preedit update in the
  markdown-view example's multiline field.
  - Temp memory allocated while a window rebuilds (in the `view` or
    `canvas` builder, and the host's own resolve passes) stays valid
    until the rebuild after the next one. Labels formatted with
    `fmt.tprintf` in a builder keep working through every paint-only
    frame, as before.
  - Temp memory allocated anywhere else in the loop (`handle`, `on_*`
    callbacks outside a rebuild, timers, driver commands, painting) is
    freed at the end of that pass of the loop.
- **Fix:** if an event handler or callback stores temp-allocated text or
  slices in your app's state and a later frame reads them, give that data
  storage the app owns: a buffer in the app struct (`fmt.bprintf`), a
  `strings.clone` with `context.allocator` that you free, or an arena you
  reset at the next rebuild. Builders need no change.
- **Check:** build with `-define:DAGDA_TEMP_CHECK=true`. Freed temp memory
  is then filled with `0xDB` bytes, so text read after its lifetime shows
  as garbage in `--snap` output and the driver's `inspect`, instead of
  working by luck. `tests/memory/temp_memory_stability.py` shows the
  resident set staying flat while scrolling, composing and switching
  windows.

## v0.27.0: italic faces load on first italic text

With lazy font loading (`sdlhost.run`, `run_multi`, embedding), the first
bold, Medium or Semibold text used to open every styled face, italics
included. The upright faces (Bold, Medium, Semibold) and the italic faces
(Italic, Bold_Italic) now open separately, so a window that draws bold
but no italic text never opens the italic files. With the system font
(Liberation Sans) and the bundled Inter, that saves about 230 to 480 KB
of resident memory at startup in the label-selection, inline-links,
mention-chips and controls-gallery examples.

`sdlhost.Font` gains one internal field, `italic_pending`, after
`styled_pending`. Fonts opened eagerly (`font_init_ex(lazy = false)`)
still open every face at once.

## v0.27.0: controls density, disabled states and custom widgets

- **What changed:**
  - `controls.Tokens` gains `density` (appended last), and `tokens` takes
    `density := .Comfortable` after `high_contrast`. Code that builds
    `Tokens` with positional fields or calls `tokens` with every argument
    still compiles.
  - `button`, `toolbar_button`, `checkbox`, `toggle_switch`, `slider`,
    `segmented`, `select_trigger`, `select` and `text_input` take
    `disabled := false` last. `Segment` gains `disabled`, and
    `Description` gains `disabled`.
  - `text_input` builds its field with the new `field`. Its output is the
    same, except that an empty caption no longer adds an accessible node
    with an empty name.
  - `shape` takes `shadow` last.
  - `field` takes `look: Field_Look` last (text size and colours, or no
    box for a document body). `scroll_end` takes `content_width` last,
    for content wider than the viewport. `text` takes `family` last.
    New `focus_group` and `group_add` declare a Group focus scope.
  - Compact density also takes one point off `font_small` (12 to 11) and
    two off `font_heading` (15 to 13), so captions and section headings
    shrink with the controls. Snapshots of compact apps change.
- **Fix:** nothing, unless you wrote to the `Ui`'s tables to get these.
  Replace the overwritten metrics with `set_density(ui, .Compact)`, faded
  and disabled elements with `disabled = true`, edits to `ui.elements`,
  `ui.button_styles`, `ui.toggles` or `ui.a11y` with the procs in
  docs/controls.md#building-your-own-controls, edit targets with their
  own field style with `field(look = ...)`, a scroll container's
  `content_size` with `scroll_end(content_width = ...)`, `ui.text_families`
  with `text(family = ...)`, and scopes appended after `ui_end` with
  `focus_group`.
- **Check:** `--snap` output of a Comfortable app that changes none of
  these is byte-identical; `python3 examples/compact-controls/tests/e2e_compact_controls.py`
  passes.

## v0.26.0: controls colours and field text (#471)

- **What changed:**
  - The light and dark `controls` themes share a new accent: `accent`
    `0x2B73DF`, `accent_hover` `0x2567CC`, `accent_pressed` `0x245DB4`.
    Light `focus` follows it, and light `danger` is now `0xCC3336`. The
    accent and danger are matched in lightness, and white text on either
    still meets WCAG AA. Dark `danger` and dark `focus` are unchanged.
  - `controls.text_input` draws its text at the theme's body size
    (`font_body`) instead of the host's legacy 24 pt, in a field
    `control_h + 4` tall (36 at the default theme) instead of 40.
  - `examples/controls-gallery` opens on an Overview page. Its pages are
    renamed from slugs like `button/standard` and `slider/continuous` to
    `overview`, `buttons`, `toolbar`, `tabs`, `lists`, `split-view`,
    `toggles`, `sliders`, `text-fields`, `dialog` and `skins`.
    `--list` prints each name and its title.
- **Fix:** no code changes. Re-record snapshots of screens that use the
  default theme's accent or danger colours, or a `controls.text_input`.
  Layouts below a text field move up 4 pt per field. Scripts that pass
  `--entry` to the gallery need the new page names.
- **Check:** your app compiles and `--snap` output differs only in those
  colours and fields. `controls-gallery --list` prints the new page names.

## v0.25.0: native window materials (#439)

- **What changed:**
  - New `dagda.Window_Material` (`.None`, `.Mica`, `.Mica_Alt`, `.Acrylic`,
    `.Sidebar`, `.Window_Background`, `.Popover`, `.Hud`) and
    `dagda.Material_Region`.
  - `sdlhost.App` appends `window_material`, `transparent_window` and
    `material_regions`.
  - `dagda.System_Appearance` appends `reduce_transparency`.
  - `controls.Tokens` appends `sheet_translucent`, `surface_translucent` and
    `raised_translucent`.
  - Apps that leave these at their zero values get opaque windows exactly as
    before; on Windows the system backdrop is never touched for them. A window has to opt
    in at creation (`window_material != .None`, `transparent_window = true`,
    or a region) before `sdlhost.set_window_material` can make it
    translucent later.
  - `--snap`, `dummy`/`offscreen` and reduce transparency (system setting,
    `DAGDA_REDUCE_TRANSPARENCY`, or the driver's `prefer reduce_transparency`)
    always paint opaque.
  - Driver `window-info` and the appearance op report the requested and
    active material, `transparent`, `material_regions` and
    `reduce_transparency`.
- **Fix:** nothing for named struct literals. Positional literals of
  `App`, `System_Appearance` or `controls.Tokens` need the new trailing
  values.
- **Check:** your app compiles and `--snap` output is unchanged. For a
  material, set `window_material = .Mica` (or a `.Sidebar` region drawn with
  `controls.material_panel`) and run `examples/window-materials` on a
  desktop session. See [window materials](window-materials.md).

## v0.25.0: component kit (#437)

- **What changed:**
  - `dagda/controls` adds dialogs (modal and non-modal), Select,
    Combobox (fuzzy filter, virtualized), toasts, split view and sidebar.
  - `sdlhost.Accessibility_Role` appends `Dialog`, `Combo_Box`, `List`,
    `List_Item`, `Status`, `Alert`, `Splitter` and `Navigation`, mapped on
    Linux, macOS and Windows.
  - `controls.Tokens` appends `success`, `warning`, `shadow_raised` and
    `shadow_popover`.
  - `controls.attach` now merges the app's own `field_styles` and
    `scroll_containers` with the kit's instead of using the kit's only when
    the app had none. An app that fills its own tables after
    `controls.ui_end` sees them on the next frame.
  - While a single-line field is focused, an explicit `key_contexts`
    binding can now claim unmodified `up`, `down`, `pageup` and `pagedown`
    before caret handling, as it already could for `escape` and `enter`.
    Unscoped global bindings still don't take them from a focused field.
  - Timer callbacks (`set_timer`, `set_interval`) can now call
    `sdlhost.request_focus`. The request applies when the callback returns
    `true` and the frame rebuilds.
  - The controls dialog has a new footer: a rule above it, a shadow, and
    buttons 9 px lower. Snapshots of dialogs built with `controls` change.
- **Fix:** a `switch` over `Accessibility_Role` with no `case:` needs cases
  for the new roles, or a `case:`. Positional `controls.Tokens` literals
  need the new trailing values. Re-record dialog snapshots.
- **Check:** your app compiles, and `examples/kit` runs. See the
  [component kit guide](component-kit.md).

## v0.25.0: backdrop blur (#443)

- **What changed:**
  - New `dagda.Backdrop_Blur` (`radius`, `tint`, optional `fallback`).
    `dagda.Surface` and `sdlhost.Graphic` append `backdrop_blur`, which
    applies to canvas graphics, styled buttons and host chrome (popovers,
    menus, dropdowns, tooltips).
  - Blur runs on the GPU renderers. Software rendering, `--snap` and high
    contrast paint the deterministic `fallback` colour instead.
    `DAGDA_BACKDROP_BLUR` forces it on or off (read once per window).
  - Nothing blurs unless the app sets it. The default palette sets no
    blur.
  - Driver `inspect` and `tree` report a blurred `Graphic` with a
    `"surface"` object (`color` from `Graphic.fill`, plus `backdrop_blur`)
    even when it has no `Surface`.
- **Fix:** nothing for named struct literals. Positional literals of
  `Surface` or `Graphic` need one more trailing value.
- **Check:** your app compiles and `--snap` output is unchanged; run
  `examples/backdrop-blur`. See [backdrop blur](backdrop-blur.md).

## v0.24.0: continuous corners (#441)

- **What changed:** `dagda.Graphic`, `dagda.Button_Style`,
  `dagda.Field_Style`, `dagda.Custom_Drawing` and `controls.Tokens` each
  append `corner_style: Corner_Style` (`.Circular` or `.Continuous`).
  The zero value is `.Circular`, which draws exactly as before; the
  built-in skins keep `.Circular`. With `.Continuous`, rounded
  rectangles, their strokes, shadows, fills, field clips and focus rings
  use curvature-continuous corners. A skin that sets
  `Tokens.corner_style = .Continuous` keeps full pills (switch and
  slider tracks) round. Driver `inspect` adds
  `"corner_style":"continuous"` to a field style that uses it.
- **Fix:** nothing for named struct literals. Positional literals of the
  structs above need one more trailing value.
- **Check:** your app compiles and `--snap` output is unchanged; setting
  `corner_style = .Continuous` with a corner radius changes the corners
  (`examples/continuous-corners`).

## v0.24.0: enter and exit animations, OKLab colours, default motion (#438)

- **What changed:**
  - `dagda.Element_Transition` appends `enter` and `exit`
    (`Transition_Presence`, built with `transition_enter` and
    `transition_exit`). An element removed while its exit is enabled
    keeps painting until the exit ends, but it leaves the driver tree,
    hit-testing and accessibility at once.
  - Colour transitions, timed and spring, now blend in premultiplied
    OKLab rather than sRGB. Their start and end colours are unchanged,
    but the colours in between differ.
  - In interactive windows, menus, submenus, popovers, tooltips and
    dropdown, colour and spelling popups fade in (110 ms) and out
    (90 ms), and standard buttons ease their hover (90 ms) and press
    (60 ms) colours. These fades are off for `--snap`, `--script`,
    `--control-stdin` and `--driven-clock`, and under reduced motion
    (where buttons snap and app enter/exit animations become a short
    opacity fade). `DAGDA_OVERLAY_MOTION=0` turns the default fades
    off; `=1` forces them on.
  - Driver `capture` finishes any running menu or popover fade before
    it reads the pixels, and `clock` counts those fades in
    `active_transitions`.
- **Fix:** nothing for named struct literals; positional
  `Element_Transition{...}` literals need two trailing values. Tests
  that capture menus in a real-time window right after opening them no
  longer need to wait. Pixel tests that compare a colour midway through
  an app transition need new expected values.
- **Check:** your app compiles and `--snap` output is unchanged; menus
  and popovers fade in an interactive window.

## v0.24.0: bundled icons (#442)

- **What changed:**
  - New package `dagda/icons` with 71 stroke icons from Lucide and
    Feather. Their image IDs resolve without an `App.images` entry,
    though an app image with the same ID wins.
  - `dagda.Button_Style` appends `icon_image_id`, `icon_size`,
    `icon_tint`, `icon_hover_tint` and `icon_disabled_tint`; a style
    that sets only icon fields keeps the button's normal face.
  - `sdlhost.App` gains `menu_icons: []Menu_Icon` (borrowed, like the
    other `App` tables); `Menu_Item` is unchanged and menus without
    icons get no extra gutter.
  - `controls` adds `icon`, `icon_by_name`, `icon_button` and
    `toolbar_icon_button`.
  - Packaged apps now include `LICENSES/Lucide-Feather-ISC-MIT.txt` in
    their notices.
- **Fix:** nothing for named struct literals; positional
  `Button_Style{...}` literals need five more trailing values (six with
  `corner_style` above).
- **Check:** your app compiles and `--snap` output is unchanged;
  `examples/icons` shows the set (see
  [image-formats.md](image-formats.md)).

## v0.24.0: momentum scrolling, overscroll and overlay scroll bars (#440)

- **What changed:**
  - `dagda.System_Appearance` appends `scrollbar_style:
    Scrollbar_Style` (`.Always` or `.Overlay`), read from the system
    setting.
  - In interactive windows, every scroll container (virtual lists,
    data table, code view, Markdown view) behaves differently:
    - mouse wheel steps ease over 110 ms;
    - trackpad scrolling coasts after a flick on Linux and Windows
      (macOS supplies its own momentum);
    - macOS rubber-bands at the edges;
    - where the system prefers overlay scroll bars, bars are thin, show
      while scrolling and fade out after 900 ms.
  - Reduced motion turns off the easing, coasting, overscroll and bar
    fades. `DAGDA_SCROLLBAR_STYLE=overlay|always`,
    `DAGDA_SCROLL_OVERSCROLL=1|0` and the driver's
    `prefer scrollbar_style` override the defaults (see
    [appearance.md](appearance.md)).
  - Headless runs keep always-visible bars, and driver `scroll`,
    `wheel`, `scroll-set` and `scroll-into-view` still land exactly and
    at once.
- **Fix:** nothing for named struct literals; positional
  `System_Appearance{...}` literals need one more trailing value. A
  test that sends real wheel events and reads the offset straight
  after should use the driver's `wheel`, or advance the clock until it
  settles.
- **Check:** your app compiles and `--snap` output is unchanged;
  scrolling with a trackpad coasts, and `examples/smooth-scroll` shows
  both bar styles.

## v0.23.0: rounded, padded text backgrounds (#460)

- **What changed:** `dagda.Text_Style` and `dagda.Text_Highlight` each
  append two optional fields: `background_radius: Maybe(f32)` and
  `background_padding: Maybe(f32)`. When neither is set, link and
  highlight backgrounds paint byte-identically to before and driver
  `inspect` omits both keys from `"highlights"`. When either is set, the
  background paints as a rounded, horizontally padded chip centred
  vertically on the glyphs' ascender and descender (see
  [styled-text.md](styled-text.md#rounded-padded-backgrounds-mention-chips-460)).
- **Fix:** nothing to do for existing apps that use named struct
  literals. Positional `Text_Style{...}` or `Text_Highlight{...}`
  literals need two trailing `nil` values.
- **Check:** your app compiles and renders unchanged; setting
  `background_radius` and `background_padding` on a `Text_Link` or
  `Text_Style_Span` paints rounded, padded chips.

## v0.23.0: open-with-only document types

- **What changed:** a `document_types` entry in `package.json` takes an
  optional `"open_with_only": true`, which offers the app under "Open
  with" for that type without making it the default (see
  [packaging.md](packaging.md#file-associations)). Without it, every
  installer registers exactly what it did before. `install.json` in the
  Dagda installer carries the same field; older ones without it mean
  `false`. Document types now reject unknown fields, as the top level
  already did, so a misspelt `open_with_only` is an error rather than a
  silent default.
- **Uninstall on Windows changed.** Both installers used to delete the
  extension's default and `Content Type` under `Software\Classes`
  unconditionally, which broke the association of another app that had
  registered the type since. They now remove them only while the default
  still names this app's ProgID (and `Content Type` still holds this
  app's MIME type). An app first installed by an Inno installer built
  with an older Dagda keeps the old unconditional removal in its uninstall
  log.
- **Upgrading a type to `open_with_only`:** the new version's installer
  releases the extension's default and `Content Type` if they still name
  this app, so users who already had the app as the default lose it on
  upgrade, unless they chose it themselves in "Open with" (Windows keeps
  that choice separately).
- **Fix:** nothing for existing manifests. Remove any field other than
  `name`, `mime`, `extensions`, `uti`, `open_with_only` and `$comment`
  from `document_types` entries.
- **Check:** `dagda-package.py` accepts your manifest; on Windows, a type
  with `open_with_only` appears under "Open with" and not as the default.

## v0.21.2: Windows display scale (#435)

- **What changed:** on Windows above 100% scaling, apps now render at the
  display's scale instead of 1x. A window opens at `App.width` and
  `App.height` times the scale (540x270 for 360x180 at 150%), and
  everything the app sees stays in logical points. On Windows,
  `Display_Info.bounds` width and height are now logical points (the origin
  stays in desktop pixels), and the `dagda` CLI's window `width` and
  `height` are logical beside `pixel_width` and `pixel_height`. Linux and
  macOS are unchanged.
- **Fix:** remove any scaling an app added on Windows to make up for 1x
  rendering (a larger `App.width`, bigger font sizes, or a zoom), or it
  will be scaled twice. Code that used `bounds.width` on Windows as
  pixels should use `pixel_bounds`.
- **Check:** at 150%, text in the app is the same size as in other apps on
  that display, and `window-info` on `--control-stdin` includes
  `content_scale=1.5000`. To check on any machine, run with
  `DAGDA_CONTENT_SCALE=1.5`. See [displays.md](displays.md#display-scale).

## v0.21.0: fixed-size windows (#427)

- **What changed:** `sdlhost.App` has a new last field, `fixed_size: bool`.
  When true, the window is created without `SDL_WINDOW_RESIZABLE`. It
  defaults to false, so windows stay resizable.
- **Fix:** nothing, if you build `App` with field names. A positional
  `App{...}` literal needs one more trailing value (`false`).
- **Check:** the app compiles, and its window still resizes.

The Dagda installer (`--installer dagda`) is new and opt-in; Inno Setup
stays the default and existing packaging commands produce the same output.
See [docs/installer.md](installer.md).

## v0.20.0: escape hatches (#173)

`Element_Kind` appends `.Custom`. Add a case to exhaustive switches.
`sdlhost.App` and `sdlhost.Render_Png_Tables` each append
`custom_drawings: []sdlhost.Custom_Drawing`. Named literals continue to work.
For a complete positional literal append a trailing `nil`, or use named fields.

```odin
// Before
app := sdlhost.App{canvas=canvas, handle=handle}
tables := sdlhost.Render_Png_Tables{graphics=graphics[:]}
// After, for an app that opts in
app := sdlhost.App{canvas=canvas, handle=handle, custom_drawings=drawings[:]}
tables := sdlhost.Render_Png_Tables{graphics=graphics[:], custom_drawings=drawings[:]}
```

See [Custom drawing, native handles and embedding](escape-hatches.md).
## v0.20.0: startup phase timing and lazy font loading (#185)

One optional field (`timing: bool`) was appended at the end of `sdlhost.Run_Options`
for the `--timing` host flag (also enabled by `DAGDA_TIMING=1`), and three
internal state fields (`styled_pending`, `fallbacks_pending`, `fallbacks_system`)
were appended at the end of `sdlhost.Font` for deferred loading of styled and
fallback font faces in `sdlhost.run`, `sdlhost.run_multi`, and `render_png`.
`font_init_ex` and `font_load_face` gain trailing default-`false` parameters
(`lazy := false` / `lazy_styled := false`), so direct callers keep eager
loading unchanged.

```odin
// Before
opts := sdlhost.Run_Options{width = 360, height = 180}
// After (named literals unchanged; positional literals append `false`)
opts := sdlhost.Run_Options{width = 360, height = 180, timing = true}
```

See [The dev loop](dev-loop.md#timing-the-edit-to-present-loop-185) for the
timing phases and benchmark script.

## v0.20.0: optional locale switching (#411)

A final field on `sdlhost.App` optionally filters the languages accepted by `prefer --locale`.
Existing named literals need no edit. A positional literal that supplied every
field can append `nil` or the callback.

```odin
// Before
app := sdlhost.App{canvas = canvas, handle = handle}
// With live language switching
app := sdlhost.App{canvas = canvas, handle = handle, supports_locale = supports_locale, on_appearance = appearance_changed}
```

See [Localisation](localisation.md) for catalogue storage and fallback.

Every app now receives the system locale, including apps that don't use
`dagda/i18n`. `Appearance.locale` reports the user's preferred language
(for example `en-US`) where it used to report `""`. A change to the system
language now calls `on_appearance`. Headless runs with no locale
environment can still report `""`.
## v0.20.0: data tables (#410)

Named literals continue to work. For positional literals, append the new optional fields or switch to named fields. For example:

```odin
// Before
node := sdlhost.Accessibility_Node{id, .Heading, "Files", 1}
// After
node := sdlhost.Accessibility_Node{id = id, role = .Heading, name = "Files", level = 1}
// A table child can identify its parent
header := sdlhost.Accessibility_Node{id = name_id, role = .Column_Header, parent = header_group_id}
```

`controls.Tokens` appends `table: Table_Colors` after `surfaces`.
`App` and `Frame` append `data_tables` (an empty slice by default).
`Accessibility_Node` appends `parent` and `Resolved_A11y_Node` appends
`parent_id`. Both also append `table` for logical indices, counts and selection.
Switches over `Accessibility_Role` should handle `.Table`, `.Column_Header`, `.Row`, `.Cell` and `.Table_Header`.
`Canvas_Element` and `Resolved_Element` append `focus` and `focus_owner`. The new `.Composite_Part` focus mode uses the owner ID for Tab traversal. A zero value keeps the existing focus behavior.
For example, change a positional `Canvas_Element{info, .Button, text, rect, false}` to
`Canvas_Element{info = info, kind = .Button, text = text, bounds = rect}`.
`Table_Model` appends `data_generation`. Existing named literals start at generation zero.
For table inspect clients, read inclusive `selected_ranges` and `selected_count`, or request
`full_selection: true` to receive the expanded `selected` array. See [data tables](data-table.md).

## v0.20.0: code view, syntax highlighting and diff theme tokens (#409)

### What changed

Dagda now ships a pure-Odin incremental table-driven syntax highlighter and diff
engine (`dagda/highlight`), a virtualised read-only code and diff view widget
with a reusable block entry point (`dagda/codeview`), and syntax/diff colour
tokens in light and dark schemes ([docs/code-view.md](code-view.md)). One field
was appended at the end of `controls.Tokens`, and one field (`wheel_target`) was
appended at the end of `dagda.Scroll_Container` and `dagda.Resolved_Scroll_Container`
so clip-only containers (such as a pinned line-number gutter) can forward wheel
scrolling to their sibling scroll container:

```odin
// before
controls.Tokens                 :: struct { /* ..., */ high_contrast: bool, surfaces: Token_Surfaces }
dagda.Scroll_Container          :: struct { /* ..., */ child_ids: []Object_Id, virtual_list: Virtual_List_Spec }
dagda.Resolved_Scroll_Container :: struct { /* ..., */ has_visible_row_ids: bool }

// after
controls.Tokens                 :: struct { /* ..., */ high_contrast: bool, surfaces: Token_Surfaces, code: highlight.Theme }
dagda.Scroll_Container          :: struct { /* ..., */ child_ids: []Object_Id, virtual_list: Virtual_List_Spec, wheel_target: Maybe(Object_Id) }
dagda.Resolved_Scroll_Container :: struct { /* ..., */ has_visible_row_ids: bool, wheel_target: Maybe(Object_Id) }
```

- `controls.tokens(scheme, scale, high_contrast)` populates `t.code` with
  `highlight.theme_light(high_contrast)` or `highlight.theme_dark(high_contrast)`.
- **Mouse-wheel dispatch over non-scrolling `Scroll_Container`s (`dagda/sdlhost/scroll.odin`)**:
  - **Before (v0.19.0)**: `scroll_handle_wheel` selected the topmost `Scroll_Container` whose viewport contained the pointer and consumed the wheel event even when that container could not scroll (`max_offset.x <= 0 && max_offset.y <= 0`), swallowing the wheel so enclosing or underlying scrollable containers did not scroll.
  - **After (v0.20.0)**: a `Scroll_Container` under the pointer that cannot scroll (`max_offset.x <= 0 && max_offset.y <= 0`) and has `wheel_target == nil` no longer swallows the wheel event; dispatch skips it and delivers the wheel to the next scrollable ancestor/container under the pointer (or leaves it unconsumed if none can scroll). A clip-only container that sets `wheel_target = target_id` forwards wheel events to `target_id` (set `wheel_target = self_id` if you explicitly want a non-scrolling container to absorb wheel events).
- Apps that do not use `dagda/highlight`, `dagda/codeview`, `Tokens.code`, or
  `Scroll_Container.wheel_target` incur zero per-frame work and paint
  byte-identically to v0.19.0.

### Fix

Named-field `controls.Tokens{...}` and `dagda.Scroll_Container{...}` literals
and calls to `controls.tokens(...)` compile unchanged. Any positional literal
must name its fields or append a trailing `{}` / `nil`. If an app relied on a
non-scrolling clip-only `Scroll_Container` to block wheel scrolling on an
enclosing scroll container, set `wheel_target = self_id` on that inner
container.
## v0.20.0: native Markdown view and read-only label copy hook (#408)

### What changed

Dagda adds a pure-Odin CommonMark + GFM parser (`dagda/markdown`) and a
native virtualized Markdown view (`dagda/markdown/view`, see
[docs/markdown.md](markdown.md)). To support optional "Copy as Markdown" and
document-level selection across virtualized read-only documents, two optional
fields were appended at the end of `sdlhost.App`:

```odin
// before
sdlhost.App :: struct {
	/* ..., */
	hover_targets:   []dagda.Object_Id,
	on_hover_change: Hover_Change_Handler,
}

// after
sdlhost.App :: struct {
	/* ..., */
	hover_targets:          []dagda.Object_Id,
	on_hover_change:        Hover_Change_Handler,
	on_label_copy:          Label_Copy_Handler,
	label_selection_source: Label_Selection_Source,
}
```

- `sdlhost.Label_Selection_Range`, `sdlhost.Label_Copy_Handler`,
  `sdlhost.Label_Selection_Source`, `sdlhost.Frame_Tables`,
  `sdlhost.set_frame_tables`, `sdlhost.current_label_selection`,
  `sdlhost.request_label_selection`, and `sdlhost.set_clipboard_text` are now
  exported from `package sdlhost`.
- Behaviour change for every app with selectable labels: scrolling with the
  wheel while dragging a label selection now extends the selection to the
  label under the pointer. Before, the selection stayed where it was until the
  pointer moved.
- Apps that leave `App.on_label_copy == nil` and `App.label_selection_source`
  zero-initialized keep exact existing plain-text copy and label selection
  behavior and incur zero per-frame work.

### Fix

Literals with **named fields** (`sdlhost.App{...}`) compile unchanged. Any
**positional** `sdlhost.App` literal needs trailing zero values (`nil, {}`) or
switching to named fields.

### Check

```sh
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/highlight -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/codeview -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/controls -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
SDL_VIDEODRIVER=dummy DAGDA_DAMAGE_CHECK=1 python3 examples/code-view/tests/e2e_code_view.py
./scripts/odin.sh test dagda/markdown -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
SDL_VIDEODRIVER=dummy DAGDA_DAMAGE_CHECK=1 python3 examples/markdown-view/tests/e2e_markdown_view.py
```
## v0.20.0: optional LCD text on horizontal-stripe displays (#413)

`sdlhost.App` appends `text_aa: Text_AA`. Existing named literals, such as
`sdlhost.App{view = view}`, still select grayscale. To enable output
discovery, use `sdlhost.App{view = view, text_aa = .Auto}`. Full positional
literals gain a trailing `.Grayscale` field. Code that constructs the
low-level `Glyph_Key`, `Shaped_Glyph_Key` or `Cached_Glyph` positionally
appends `false` for the LCD flag. Zero-initialized fonts still use grayscale. See the
[LCD settings and capture behaviour](glyph-atlas.md#horizontal-lcd-text-at-1-413).

## v0.19.0: single-line text centres on capital height (#398)

A button or a single-line label with `valign = .Middle` (the default)
now aligns its capital letters and digits with the centre of the face.
Previously the host centred the font's em box and added the ascender.
With a tall-ascender font, switching to the cap-height baseline typically
moves the text up 1–3 pixels. Dropdowns, menu rows, tooltips, KeyTips,
palette rows and plain single-line fields use the same alignment. Field
selections, carets and preedit decorations follow the text.

Both releases accept the same literal, for example
`{font_size = 18, valign = .Middle}`. Remove any manual vertical offset
added to compensate for low text. Keep the font, window size and output
density fixed, rerun `--snap`, and update reference images after checking
the text against adjacent icons. Top-aligned labels and multiline text
keep their previous layout.

The toolbar below uses Adwaita Sans. The chevrons mark the same position in both captures.

| Before | After |
| --- | --- |
| ![Toolbar before cap-height alignment](images/optical-center-before.png) | ![Toolbar after cap-height alignment](images/optical-center-after.png) |
## v0.19.0: opt-in hovered-element callback and driver hover ops (#400)

### What changed

Applications can now observe changes in the hovered element target(s) on the
host thread and request a frame rebuild only when the target changes (for
example to reveal per-row action toolbars in a message list; see
[docs/hover.md](hover.md)). Two fields were appended at the end of
`sdlhost.App` and one field was appended at the end of `sdlhost.Multi_App`:

```odin
// before
sdlhost.App :: struct { /* ..., */ disable_dirty_regions: bool }
sdlhost.Multi_App :: struct { /* ..., */ on_open_url: proc(...), on_second_instance: proc(...) }

// after
sdlhost.App :: struct {
	/* ..., */ disable_dirty_regions: bool,
	hover_targets:   []dagda.Object_Id,
	on_hover_change: Hover_Change_Handler,
}
sdlhost.Multi_App :: struct {
	/* ..., */ on_open_url: proc(...), on_second_instance: proc(...),
	on_hover_change: Multi_Hover_Change_Handler,
}
```

- The existing `App.on_hover` passive motion callback is unchanged.
- `sdlhost.set_hover_targets` updates the current window's borrowed
  `hover_targets` slice from the host thread (for dynamic lists whose visible
  row count varies).
- Two per-window driver ops were added in both `sdlhost.run` and
  `sdlhost.run_multi`: `{"op":"hover"}` (Read) and `{"op":"hover-set"}`
  (Mutate), wrapped by `dagda-client <sock> hover [id | clear | <x> <y>]`.
- Touch mouse events (`SDL_TOUCH_MOUSEID`, including touch presses and drags)
  and `SDL_EVENT_FINGER_*` clear hover (`outside = true` and button hover fill)
  instead of establishing sticky hover; `SDL_EVENT_WINDOW_MOUSE_LEAVE` and
  `SDL_EVENT_PEN_PROXIMITY_OUT` clear both hover target tracking and button
  hover fill.
- Apps that do not set `App.on_hover_change` or `Multi_App.on_hover_change`
  incur zero per-frame hover-target work and zero extra rebuilds. Apart from
  the window-leave and touch hover-fill clearing noted above, they paint
  identically (initial `--snap` frames and pointer-inside frames are
  byte-identical).

### Fix

Literals with **named fields** (`sdlhost.App{...}`, `sdlhost.Multi_App{...}`)
compile unchanged. Any **positional** `sdlhost.App` literal needs trailing
`nil, nil`, and any positional `sdlhost.Multi_App` literal needs a trailing
`nil` (or switch to named fields).

### Check

```sh
SDL_VIDEODRIVER=dummy python3 examples/hover-actions/tests/e2e_hover_actions.py
SDL_VIDEODRIVER=dummy DAGDA_DAMAGE_CHECK=1 python3 examples/hover-actions/tests/e2e_hover_actions.py
```

## v0.19.0: variable UI fonts supply missing styles (#399)

On macOS, live windows using the default system UI font now draw
`style = {bold = true}` in SF Bold, `{italic = true}` in SF Italic (found as
`SFNSItalic.ttf`; it drew upright before), and `{bold = true, italic = true}`
in a bold italic. Headless runs normally use Arial.
Set `DAGDA_FONT_SYSTEM=1` to see the system font there too. In the stock
styled-text example, “Café” becomes bold and the wider glyphs move “Big”
to the right. Line breaks, caret positions and screenshots can also change.

The same change applies to variable fonts such as Adwaita Sans that
supply bold as an instance in the regular or italic file. There is no
switch for the old style lookup. To keep the old appearance of a span that fell
back to regular, remove the `bold` flag. For example, change
`style = {bold = true, underline = true}` to `style = {underline = true}`.
Clear `italic` too if the span previously fell back to upright.

## v0.19.0: corner radius and borderless mode on editable text fields (#397)

### What changed

`dagda.Field_Style` now supports rounded corners and a borderless box mode for
editable text fields ([Styles for editable fields](field-font-size.md#corner-radius-and-borderless-box-mode-397)).
Two optional fields were appended to `dagda.Field_Style`, and a new enum
`dagda.Field_Box` was added:

```odin
// before
dagda.Field_Style :: struct {
	id:        Object_Id,
	font_size: Maybe(f32),
}

// after
dagda.Field_Box :: enum u8 {
	Box,  // field fill, resting border, and focus border (default)
	None, // no fill, no resting border, and no focus border
}

dagda.Field_Style :: struct {
	id:            Object_Id,
	font_size:     Maybe(f32),
	corner_radius: Maybe(f32),
	box:           Maybe(Field_Box),
}
```

- When `corner_radius` and `box` are omitted (`nil`), editable fields paint
  byte-identically to v0.18.0 and emit the same driver `inspect`/`tree` JSON.
- When `corner_radius` is positive, the field paints an anti-aliased rounded
  fill, 1-pt resting border, and 2-pt focus border drawn as rounded contours
  like rounded buttons, and clips selection, caret, preedit, and text to the
  rounded inner box. The borders scale with display density, so at 2x a rounded
  field's borders are 2 and 4 device pixels where a sharp field's are 1 and two
  1-pixel lines.
- When `box = .None`, the field paints no background fill, no resting border,
  and no focus border (suppressing the sharp focus rectangle); focus remains
  visible through the caret, active selection highlight, and IME preedit.
- Driver `inspect` and `tree` include `"corner_radius"` and `"box"` inside
  `"field_style"` only when explicitly set.

### Fix

- Struct literals with **named fields** (`dagda.Field_Style{id = 1, font_size = 14}`)
  compile unchanged.
- Positional `dagda.Field_Style{1, 14}` literals must name their fields or
  append trailing `nil, nil`.

### Check

```sh
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda -collection:dagda=.
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/driver -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
SDL_VIDEODRIVER=dummy DAGDA_DAMAGE_CHECK=1 python3 examples/field-styles/tests/e2e_field_styles.py
```
## v0.19.0: smooth 1x text rendering (#396)

### What changed

Grayscale text now rasterizes with light vertical-only hinting
(`FT_LOAD_TARGET_LIGHT`), 4-phase horizontal subpixel positioning at 1× and
fractional scales (`< 1.75×`, up to 48 px), horizontal physical-pixel rounding
instead of logical-`x` flooring at all scales (vertical baseline placement is
unchanged), and a foreground-luminance coverage LUT (lifting light-on-dark
mid-tones while keeping dark-on-light close to plain sRGB blending once stem
darkening is applied; see
[docs/glyph-atlas.md](glyph-atlas.md#smooth-1-text-rendering-396)).

One opt-out field was appended at the end of `sdlhost.App` and
`sdlhost.Render_Png_Tables`:

```odin
// before
sdlhost.App :: struct {
	/* ..., */
	menu_bar:              Menu_Bar_Mode,
	disable_dirty_regions: bool,
}
sdlhost.Render_Png_Tables :: struct {
	/* ..., */
	scroll_containers: []dagda.Scroll_Container,
	wrap_text_targets: []dagda.Object_Id,
}

// after
sdlhost.App :: struct {
	/* ..., */
	menu_bar:              Menu_Bar_Mode,
	disable_dirty_regions: bool,
	disable_smooth_text:   bool, // true (or DAGDA_LEGACY_TEXT=1) restores v0.18.0 text rendering
}
sdlhost.Render_Png_Tables :: struct {
	/* ..., */
	scroll_containers:   []dagda.Scroll_Container,
	wrap_text_targets:   []dagda.Object_Id,
	disable_smooth_text: bool, // also inherited from active App.disable_smooth_text during live exports
}
```

Existing `sdlhost.App` and `sdlhost.Render_Png_Tables` literals compile as
written.

### What you might see

- Non-text pixels are unchanged (byte-identical to v0.18.0).
- Text pixels in `--snap` and `capture` output change because glyphs now use
  light hinting, subpixel horizontal placement and gamma-corrected coverage.
  Update stored visual reference images for text-bearing screens, or set
  `App.disable_smooth_text = true` / `DAGDA_LEGACY_TEXT=1` to keep exact
  v0.18.0 text bytes.
- Shaped text measurements (`measure_text`, `measure_text_metrics`,
  `measure_styled_text`, and `--tree` / `audit.json` bounds for straight text)
  are unchanged because shaping already used unhinted `kb_text_shape` advances.
  Curved `text-on-path` extents (`text_path.extent`, `bounds`, `drawn`, and
  `drawn_pixels`) come from the glyph bitmaps actually drawn, so with smooth
  text on they may shift by about 1 px from v0.18.0; with
  `DAGDA_LEGACY_TEXT=1` they are unchanged.
  Only the unshaped fallback path
  (`font_logical_advance`, when a font cannot be parsed by the shaper) now
  reads `FT_LOAD_TARGET_LIGHT` advances instead of full-hinted advances.

### How to check

Run your app with `--snap` and compare against a run with
`DAGDA_LEGACY_TEXT=1`: the `--legacy` / `DAGDA_LEGACY_TEXT=1` output is
byte-identical to v0.18.0, and the default output differs only inside text
regions.

## v0.19.0: rectangle fills snap to device pixels (#329, #319)

### What changed

Plain rectangle fills and borders (element fills, carets, selections,
preedit underlines, menu and popup fills) now snap each edge to the
nearest device-pixel centre, `[ceil(x - 0.5), ceil(x + w - 0.5))`, on every
renderer. Before, the software renderer truncated fractional edges while GPU
renderers rounded them, so the two drew different columns. No API changed.

### What you might see

- Rectangles already on whole device pixels draw exactly as before.
- A fill or caret at a fractional x can move by one pixel column in
  `--snap` and `capture` output from the software renderer. Update stored
  reference images; the GPU renderers already drew the new columns.
- A fill narrower than one pixel that covers no pixel centre now paints
  nothing on every renderer (it used to paint one column on some).
- Anti-aliased edges of rounded rectangles and ellipses, and translucent
  fills, still blend on the GPU and may differ from software by up to two
  levels per channel (#319). See [capture.md](capture.md).

### How to check

Rebuild and compare `--snap` output before and after. Only fractional
rectangles should move, by at most one column or row.

## v0.19.0: staging floors are bounded (#393)

When an unrelated feed replaces a chain, a legacy directive expiring in 2035
used to hold up a fresh rotation expiring in 30 days. The new floor uses only
`issued` to order rotations across feeds. A fresh signed directive can stage
immediately if the displaced directive had only an expiry and there is no
later or equal inherited `issued` timestamp. Include `issued` in hand-written
directives that must clear a shared floor. Explicit recovery keeps the
existing floor and leaves a format-1 state file in format 1.

## v0.19.0: isolated updater keys can rotate (#389, #390)

Existing `update.Config` literals compile as written. With the default
`allow_key_recovery = false`, a build with an unrelated key previously
ignored its own signed rotation announcements. It now persists a signed
stage or cancellation under its compiled key and can follow the subsequent
cutover. This replaces any other chain sharing the state directory and
preserves retired keys and the displaced chain's staging floor. Give independently
rotating test and production feeds separate state directories or app IDs.
An isolated build with an unwritable state directory now fails rotation checks
with `State_Error`. Older updaters also report `State_Error` when the shared
file carries a format-2 staging floor. Subsequent saves retain format 2. Deleting
`update-keys.json` restores the older updater but also drops the floor and the
chain (see "Persisted key state" in docs/updates.md). Upgrade every build that
shares an app ID or state directory to 0.19 or later before any of their feeds
rotates.

An otherwise valid older-version manifest with a future `issued` now yields
`Up_To_Date` and leaves rotation state intact. Current and newer staging
and cancellation manifests still enforce the clock bound.

## v0.18.0: update manifest expiry and signing-key rotation (#372)

### What changed

Signed update manifests ([App updates](updates.md), #372) now support signed
`"expires"` and `"issued"` RFC 3339 timestamps and an optional signed
`"next_key"` field (64-hex public key to stage rotation, or `null` to cancel
a staged key). Two enum values were appended to `update.Error`, six fields
were appended to `update.Config`, and seven fields were appended to
`update.Offer`:

```odin
// before
update.Error :: enum u8 { /* ..., */ Install_Failed, Cancelled }
update.Config :: struct { /* ..., */ fetch: Fetch_Proc, fetch_data: rawptr }
update.Offer :: struct { version, notes, kind, url, size, sha256 }

// after
update.Error :: enum u8 { /* ..., */ Install_Failed, Cancelled, Manifest_Expired, State_Error }
update.Config :: struct {
	/* ..., */ fetch: Fetch_Proc, fetch_data: rawptr,
	clock_tolerance:    Maybe(time.Duration), // nil means DEFAULT_CLOCK_TOLERANCE (24 h); 0 is strict
	allow_no_expiry:    bool,                 // false refuses manifests without "expires"
	state_dir:          string,               // "" means <user_data_dir>/<app_id>/update
	now:                Now_Proc,             // nil means time.now()
	now_data:           rawptr,
	allow_key_recovery: bool,                 // false isolates unrelated compiled keys; true lets recovery builds retire prior chains
}
update.Offer :: struct {
	version, notes, kind, url, size, sha256,
	expires:         time.Time,
	has_expires:     bool,
	next_key:        [32]u8,
	has_next_key:    bool,
	issued:          time.Time,
	has_issued:      bool,
	cancel_next_key: bool,
}
```

**Default policy and operational changes:**

- **Default expiry policy and rollout order:** By default
  (`allow_no_expiry = false`), `update.Updater` refuses signed manifests that
  omit `"expires"` (`Error.Bad_Manifest`), preventing indefinite replay of
  pre-v0.18.0 manifests. **Re-sign your published manifests in the new format
  before shipping a v0.18.0 build**, because v0.18.0 refuses legacy manifests
  unless you opt in with `allow_no_expiry = true`. Pre-v0.18 installs ignore
  `"expires"` and `"issued"` safely.
- **Re-signing cadence:** `scripts/dagda-package.py update-manifest` writes
  `"issued"` and `"expires"` 30 days ahead by default (`--max-age 30d`,
  refusing past timestamps unless `--allow-past-expiry` is passed and warning
  above 90 days). With the default 30-day lifetime and 24-hour clock
  tolerance, installs stop seeing updates roughly 31 days after the last
  publish and report `Manifest_Expired` until a freshly signed manifest is
  uploaded. Schedule periodic manifest re-signing (e.g. every 2–3 weeks,
  using a hardware token / `DAGDA_UPDATE_SIGN_COMMAND` or an offline signing
  ceremony to preserve offline-key security) or choose a longer `--max-age`.
- **Pre-v0.18 installs and key rotation:** Pre-v0.18 installs ignore
  `"next_key"` and will be stranded by a signing-key cutover (they refuse
  `K2`-signed manifests and need a manual update to a build compiled with
  `K2`). Wait until users have moved to v0.18+ before cutting over, or plan
  a manual upgrade path for older installs.
- **Cutover and lagging CDN edges:** Once an install verifies a `K2`-signed
  manifest, `K1` is permanently retired; any lagging CDN edge still serving a
  stale `K1`-signed manifest afterward is refused with `Bad_Signature`. Purge
  CDN caches when cutting over.
- **Compromised or abandoned staged keys:** Treat any abandoned staged key as
  compromised and publish a newer manifest with `--cancel-next-key`
  (`"next_key": null`). Be aware of the race with any install that already
  staged the key before seeing the cancel; see the threat model in
  [App updates](updates.md#threat-model) for full recovery with a fresh
  compiled-in key.
- Apps that do not use `dagda/update` are unaffected.

### Fix

- Literals with **named fields** (`update.Config{...}`) compile unchanged.
  Positional literals for `update.Config` or `update.Offer` must name their
  fields or append trailing zero values.
- Exhaustive `switch` statements on `update.Error` must add
  `.Manifest_Expired` and `.State_Error` cases (or use `#partial switch`).
- Re-sign published manifests with the updated `dagda-package.py update-manifest`
  before shipping a v0.18.0 build (and schedule periodic re-signing before
  `"expires"` lapses). If your app must temporarily accept legacy manifests
  without `"expires"` during migration, set `allow_no_expiry = true` in
  `update.Config` (and pass `--allow-no-expiry` to `update-verify`).

### Check

```sh
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/update -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
python3 tests/packaging/test_update_manifest.py
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/updates/tests/updates_e2e_test.py
```

## v0.18.0: redraw only changed regions (#363)

### What changed

Dirty-region partial repaints ([Dirty-region partial repaints](dirty-regions.md),
#363) are enabled by default for live hardware-accelerated windows, caching the
previous frame in a persistent render-target texture and repainting only 64 × 64
device-pixel tiles whose hashes changed (the CPU `software` renderer defaults to
direct full repaints unless `DAGDA_DAMAGE_CHECK=1` is active). One opt-out field
was appended at the end of `sdlhost.App` (and one internal state field at the
end of `sdlhost.Host`), and five fields were added to each frame record of the
`perf` driver op:

```odin
// before
sdlhost.App :: struct { /* ..., */ menu_bar: Menu_Bar_Mode }
// after
sdlhost.App :: struct { /* ..., */ menu_bar: Menu_Bar_Mode, disable_dirty_regions: bool }
```

The `perf` driver op (`{"op":"perf"}`) now includes `"damage_full"`,
`"dirty_tiles"`, `"total_tiles"`, `"repainted_pixels"`, and `"total_pixels"` in
each frame object.

Apps can opt out of partial repaints in code with
`sdlhost.App{..., disable_dirty_regions = true}` or at runtime with
`DAGDA_FULL_REPAINT=1`. Build with `-define:DAGDA_DAMAGE_CHECK=true` (or run
with `DAGDA_DAMAGE_CHECK=1`) to verify partial repaints pixel-for-pixel against
full repaints.

### Fix

Literals with **named fields** (`sdlhost.App{...}`) compile unchanged. Any
**positional** `sdlhost.App` literal needs a trailing `false` (or switch to
named fields). Existing `perf` consumers that read JSON fields by name are
unaffected.

### Check

Build with the pinned compiler and compare `--snap` PNG and `--tree` JSON
before and after the upgrade: both are byte-identical. Run your app with
`DAGDA_DAMAGE_CHECK=1` to confirm every partial repaint matches a full repaint
pixel for pixel.

## v0.18.0: driver bounds, capture and hit-test for level and upright `.Line` elements (#335)

### What changed

Since #320, a `.Line` with zero-height (level) or zero-width (upright) bounds
paints its stroke band, but the driver still saw its zero-size bounds. One
field was appended at the end of `dagda.Frame` and one internal field at the
end of `sdlhost.Host`:

```odin
// before
dagda.Frame :: struct { /* ..., */ text_links: []Resolved_Text_Link, inline_images: []Resolved_Inline_Image }
sdlhost.Host :: struct { /* ..., */ inline_text: Inline_Text_State, native_menu: Native_Menu_State }
// after
dagda.Line_Extent :: struct { id: Object_Id, half_across: f32 }
dagda.Frame :: struct { /* ..., */ text_links: []Resolved_Text_Link, inline_images: []Resolved_Inline_Image, line_extents: []Line_Extent }
sdlhost.Host :: struct { /* ..., */ inline_text: Inline_Text_State, native_menu: Native_Menu_State, line_extents: [dynamic]dagda.Line_Extent }
```

For a level or upright `.Line` whose first transitioned `Graphic` paints a
visible stroke (`stroke.a > 0`, positive finite `stroke_width`), the host
records its logical stroke half-width in `Frame.line_extents` and widens the
zero axis of its current bounds at query time:

- `tree` (and `--tree`) now report non-null `drawn` and `drawn_pixels` covering
  the stroked box (clipped as usual by the canvas, zoom region, scroll
  container and window), instead of `null`;
- `capture <id>` returns the line's stroke band PNG instead of `Not_Drawn`;
- `hit-test` (and `dagda.hit_test`) hits the stroked box (respecting rotation
  and clips) instead of never matching the line;
- real pointer input changes too: `dagda.hit_test` drives clicks, hover,
  tooltips, drop targets and dropdown presses, so the stroke band of a level or
  upright `.Line` drawn after another element now takes those events instead of
  the element underneath. A decorative line should not overlap clickable
  elements, or should be drawn before them;
- a level or upright line with opacity 0 (fixed, or mid-fade) reports `drawn`
  as null and is not hit, because it paints nothing;
- `bounds` and `canvas_bounds` in `inspect` / `tree`, and the painted pixels,
  are unchanged.

Lines with non-zero width and height, unstroked lines, and all other elements
keep their exact previous reports. Apps without level or upright `.Line`
elements allocate nothing; one pass over elements per rebuild when
`App.graphics` is set.

### Fix

Named-field `dagda.Frame` literals compile unchanged. Any positional
`dagda.Frame` or `sdlhost.Host` literal must name its fields or append a
trailing `nil` / `{}`. Any test or script that previously asserted
`"drawn":null` or `Not_Drawn` for a stroked zero-height or zero-width `.Line`
should expect its stroked box instead.

### Check

Build with the pinned compiler and run:

```sh
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda -collection:dagda=.
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/driver -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
SDL_VIDEODRIVER=dummy python3 examples/dashed-strokes/tests/e2e_dashed_strokes.py
```

## v0.18.0: the macOS system menu bar and `App.menu_bar`

### What changed

An app can now show `App.menus` in the macOS system menu bar instead of
the drawn bar ([The macOS menu bar](native-menus.md), #352). It is opt-in.
One field was added at the end of `sdlhost.App`, and one at the end of the
host's internal `Host`:

```odin
// before
sdlhost.App :: struct { /* ..., */ menu_access_keys, skin_report }
// after
sdlhost.App :: struct { /* ..., */ menu_access_keys, skin_report, menu_bar: Menu_Bar_Mode }
sdlhost.Menu_Bar_Mode :: enum u8 { Drawn, Platform, Native_And_Drawn }
```

The zero value, `.Drawn`, keeps the drawn bar on every platform, so an app
that sets nothing paints and inspects exactly as before, on macOS too.

With `menu_bar = .Platform` on macOS with a Cocoa window, while the system
menu bar shows the menus:
`menu.title` entries leave driver `inspect` (menu items stay, and
`invoke` works as before), nothing is painted or hit-tested where the drawn
bar was, and F10, Alt+letter and menu-bar KeyTips open nothing, as with
`App.menus_hidden`.

### Fix

Nothing, to keep the drawn bar. To use the system menu bar on macOS, set
`menu_bar = .Platform`, and let the builder move content up into the drawn
bar's 32-point strip when there is no drawn bar:

```odin
lift := sdlhost.menu_bar_is_native() ? sdlhost.MENU_BAR_HEIGHT : 0
title := dagda.Rect{80, 120 - lift, 800, 60}
```

`menu_bar_is_native()` is false on Linux, Windows and headless runs, so the
layout and captures there are unchanged. A macOS test that clicks
`menu.title` entries in a Cocoa window, or compares a Metal frame of the
drawn bar, runs with `DAGDA_NATIVE_MENU=0`; tests under
`SDL_VIDEODRIVER=dummy` need nothing. `DAGDA_NATIVE_MENU=1` puts an app that
has not opted in into the system menu bar, for trying it out.

### Check

Run the opted-in app on macOS: its menus are in the system menu bar, and Help >
Search finds a command. `DAGDA_NATIVE_MENU_TRACE=1` prints the installed
menus. `python3 examples/menu-bar/tests/e2e_native_menu.py` checks them.

## v0.18.0: WebP, animated GIF and APNG, and SVG icons (#344)

### What changed

[Image formats](image-formats.md) (#344) append enum values and optional
monochrome tint / pixel-budget fields at the end of `Image_Source`, `Graphic`,
`dagda.Surface_Image`, and `sdlhost.App`, and add `--clock driven|real` as a
host CLI flag alongside `--driven-clock`:

```odin
// sdlhost.Image_Source: before
{id, format: enum {RGBA, PNG, JPEG}, width, height, bytes, scale,
 sampling, async, placeholder, max_width, max_height}
// sdlhost.Image_Source: after
{id, format: enum {RGBA, PNG, JPEG, WebP, GIF, APNG, SVG}, width, height, bytes, scale,
 sampling, async, placeholder, max_width, max_height, tint: dagda.Color}

// sdlhost.Graphic: before
{..., surface: Maybe(dagda.Surface)}
// sdlhost.Graphic: after
{..., surface: Maybe(dagda.Surface), image_tint: dagda.Color}

// dagda.Surface_Image: before
{id, fit, slice_left, slice_top, slice_right, slice_bottom, slice_tile_center}
// dagda.Surface_Image: after
{id, fit, slice_left, slice_top, slice_right, slice_bottom, slice_tile_center, tint: Color}

// sdlhost.App: before
{..., masked_fields: []dagda.Masked_Field}
// sdlhost.App: after
{..., masked_fields: []dagda.Masked_Field, image_max_pixels: i64}
```

The zero value (`{0, 0, 0, 0}` for tint; `0` for `image_max_pixels`, meaning
`IMAGE_DEFAULT_MAX_PIXELS` = 64 megapixels) leaves colours untouched and caps
decoded image headers across every format before allocating pixel buffers.
APNG animation is opt-in via `format = .APNG`; `format = .PNG` stays strictly
static. Static RGBA, PNG, and JPEG images paint byte-identically and incur zero
per-frame animation work. `scripts/setup-odin.sh` / `.ps1` and `scripts/odin.sh`
/ `.ps1` compile the vendored C decoders (`dagda/sdlhost/imgdec/`) into
`.tools/imgdec/` automatically (rebuilding on source hash changes).

### Fix

Named-field literals compile unchanged. Positional literals for `Image_Source`,
`Graphic`, `dagda.Surface_Image`, or `sdlhost.App` must append a trailing `{}`
/ `0` for the new field, or switch to named fields. Apps decoding single images
larger than 64 megapixels can raise or disable the limit via
`App.image_max_pixels`.

### Check

Build with `./scripts/odin.sh` and run `python3 examples/image-formats/tests/e2e_image_formats.py`.

## v0.18.0: native display density by default

Before v0.18.0, a window requested SDL's high-density backing buffer only
with `DAGDA_SDL_HIGH_PIXEL_DENSITY=1`. Single- and multi-window apps now
request it by default. A 360 × 180 window on a 2× display has 720 × 360
output pixels. Text is rasterized at the backing density. Existing
`sdlhost.App{}` and `sdlhost.Run_Options{}` literals still compile.

Both `sdlhost.run` and `sdlhost.run_multi` accept the same policy in
the appended `Run_Options.density` field. The previous literal
`sdlhost.Run_Options{}` uses `.Default`, which requests native density
for live windows and 1× for headless output. To request the old window
mode in code, use `sdlhost.Run_Options{density = .One_X}`. Select
`.Native` to request display density even for a snapshot.

`DAGDA_SDL_HIGH_PIXEL_DENSITY=0` overrides any of these settings with
1×. Values `0`, `false`, `no`, and `off` select 1×. Values `1`, `true`,
`yes`, and `on` select native density. Matching is case-insensitive.
An empty or unrecognized value emits a warning and uses the app’s policy. The display and
SDL video driver determine the resulting scale. Inspect and hit-test
coordinates are logical window points. A live capture uses physical
pixels. Its JSON and the driver's tree give the conversion in `scale.x`
and `scale.y`.

At 1×, ordinary text on Metal now uses the SDL software renderer's
integer blending rules. Antialiased edges can differ from v0.17 Metal
captures at the same density. At native 2×, glyph masks have twice the
linear resolution of the old magnified masks.

`dagda verify` explicitly starts its children with SDL's dummy video
driver and software renderer. That driver supplies one backing pixel per
window point, including when the app requests native density. The
report records this fixed environment as `"pixel_density":1`. The
matrix's text scale changes font size independently. To capture display
density on a Retina Mac, select Cocoa with `.Native` or the environment
override. See [capture](capture.md) and the [benchmark](glyph-atlas.md).

## v0.18.0: inline links, mentions, strikethrough and image runs (#342)

### What changed

Inline links, entity mentions, strikethrough and inline image runs in styled text ([Styled text layout](styled-text.md), #342) appended fields at the end of `dagda.Text_Style`, `dagda.Frame`, and `sdlhost.App`, and one value at the end of `sdlhost.Accessibility_Role`:

```odin
// before
dagda.Text_Style          :: struct { /* ..., */ background: Maybe(Color) }
dagda.Frame               :: struct { /* ..., */ field_styles: []Field_Style }
sdlhost.App               :: struct { /* ..., */ field_styles: []dagda.Field_Style }
sdlhost.Accessibility_Role :: enum { /* ..., */ Label, Menu, Menu_Item }
// after
dagda.Text_Style          :: struct { /* ..., */ background: Maybe(Color), strikethrough: Maybe(bool) }
dagda.Frame               :: struct { /* ..., */ field_styles: []Field_Style, text_links: []Resolved_Text_Link, inline_images: []Resolved_Inline_Image }
sdlhost.App               :: struct { /* ..., */ field_styles: []dagda.Field_Style, text_links: []dagda.Text_Link, inline_images: []dagda.Inline_Image }
sdlhost.Accessibility_Role :: enum { /* ..., */ Label, Menu, Menu_Item, Link }
// new types (dagda/inline_text.odin): Text_Link, Resolved_Text_Link (with bounds and per-line rects), Inline_Image, Resolved_Inline_Image
```

Zero values leave every app unchanged with zero extra per-frame work, identical pixels, and identical driver JSON (`"links"` and `"inline_images"` are omitted when an element has none). No new driver ops were added: links reuse `invoke`, `inspect`/`tree`, `focus`, and `focus-set`.

### Fix

Literals with **named fields** (`dagda.Text_Style{...}`, `sdlhost.App{...}`) compile unchanged. Any **positional** `dagda.Text_Style`, `dagda.Frame`, or `sdlhost.App` literal needs trailing `nil`s (or switch to named fields). Any exhaustive `switch` on `sdlhost.Accessibility_Role` needs a `.Link` case.

### Check

Build with the pinned compiler and compare `--snap` PNG and `--tree` JSON before and after the upgrade on apps that do not set `text_links`, `inline_images`, or `strikethrough`: both are byte-identical.

## v0.18.0: font size for plain editable fields

### What changed

Per-field font sizes for plain editable fields ([Font size for plain editable
fields](field-font-size.md), #355) added `dagda.Field_Style` and appended one
field at the end of `dagda.Frame`, `sdlhost.App`, and `sdlhost.Host`. Existing
fields keep their order, and apps that set no `App.field_styles` do zero extra
work per frame and paint byte-identically to before:

```odin
// dagda.Frame
// before: { ..., masked_fields: []Masked_Field }
// after:  { ..., masked_fields: []Masked_Field, field_styles: []Field_Style }

// sdlhost.App
// before: { ..., masked_fields: []dagda.Masked_Field }
// after:  { ..., masked_fields: []dagda.Masked_Field, field_styles: []dagda.Field_Style }

// sdlhost.Host
// before: { ..., masked_fields: [dynamic]dagda.Masked_Field, secure_input: Secure_Input_State }
// after:  { ..., masked_fields: [dynamic]dagda.Masked_Field, secure_input: Secure_Input_State, field_styles: [dynamic]dagda.Field_Style }
```

Field padding does **not** scale with `Field_Style.font_size` (horizontal inset
stays 16 pt, multiline vertical inset stays 12 pt, clamped for compact boxes),
so mixed-size fields align with each other, with `Styled_Text_Entry` fields,
and with read-only labels.

`text_edit_layout`, `text_edit_multiline_layout`, `text_edit_content_metrics`,
and `text_edit_hit_test_offset` gained a trailing optional parameter
`id: Maybe(dagda.Object_Id) = nil`. One read-only driver op (`{"op":"ime-area"}`)
was registered on both `sdlhost.run` and `sdlhost.run_multi`, and
`{"op":"input"}` gained `"kind":"preedit"`.

### Fix

Literals with **named fields** compile unchanged. Any **positional** literal
for `dagda.Frame`, `sdlhost.App`, or `sdlhost.Host` must name its fields or
append the trailing `nil` / `{}` value.

### Check

Build with the pinned compiler, run `SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/sdlhost -collection:dagda=.`
and `SDL_VIDEODRIVER=dummy python3 examples/field-font-size/tests/e2e_field_font_size.py`,
and confirm `--snap` PNG and `--tree` JSON are byte-identical before and after
on apps without `App.field_styles`.

One measurement change for apps that set no field styles: canvas auto-layout no longer measures an editable field with `App.styled_texts` or `App.text_families` at a stray `App.label_styles` font size for that ID (painting already ignored it). It measures at the field size, 24 pt unless `App.field_styles` sets one, so such an app's layout bounds can change. Give the field a `Field_Style` with the size you meant.

## v0.18.0: Layout containers (`Stack`, `Wrap`, RTL)

### What changed

Layout containers ([Layout Containers](layout.md), #338) append two values to
`dagda.Layout_Kind` and four fields at the end of `dagda.Layout_Node`:

```odin
// before
dagda.Layout_Kind :: enum { Element, Row, Column }
dagda.Layout_Node :: struct {
	kind, position, element_index, children,
	width, height, min_width, max_width, min_height, max_height,
	grow, shrink, gap, padding, align, justify, bounds,
}
// after
dagda.Layout_Kind :: enum { Element, Row, Column, Stack, Wrap }
dagda.Layout_Node :: struct {
	kind, position, element_index, children,
	width, height, min_width, max_width, min_height, max_height,
	grow, shrink, gap, padding, align, justify, bounds,
	cross_gap:  Maybe(f32),
	align_self: Maybe(Layout_Align),
	valign:     Maybe(Layout_Align),
	direction:  Layout_Direction,
}
```

All four trailing fields default to zero/nil (`cross_gap = nil` inherits `gap`,
`align_self = nil` inherits container `align`, `valign = nil` inherits `align`,
`direction = .Inherit` resolves to `.LTR` at the root). `layout_element`,
`layout_row`, and `layout_column` also append optional defaulted parameters at
the end. Existing apps that use named fields or the helper constructors compile
unchanged and produce identical bounds and pixels.

### Fix

- Any exhaustive `switch` on `dagda.Layout_Kind` must handle `.Stack` and
  `.Wrap` (or use `#partial switch`).
- Any positional `dagda.Layout_Node` literal must name its fields or append
  `, nil, nil, nil, .Inherit`.

## v0.18.0: masked password fields

### What changed

Masked password fields ([Masked password fields](masked-fields.md), #347)
added `dagda.Masked_Field` and appended fields and enum values at the end
of existing types. Existing fields and ordinals keep their order, and apps
that set no `App.masked_fields` paint and inspect identically to v0.17.0:

```odin
// dagda.Frame
// before: { ..., surface_reports: []Surface_Report }
// after:  { ..., surface_reports: []Surface_Report, masked_fields: []Masked_Field }

// sdlhost.App
// before: { ..., skin_report: ^Skin_Report }
// after:  { ..., skin_report: ^Skin_Report, masked_fields: []dagda.Masked_Field }

// sdlhost.Text_Command_State
// before: { has_field, field_id, has_selection, has_text, has_clipboard, composing }
// after:  { has_field, field_id, has_selection, has_text, has_clipboard, composing, masked: bool }

// sdlhost.Accessibility_State
// before: enum { ..., Indeterminate, Disabled }
// after:  enum { ..., Indeterminate, Disabled, Secure }

// sdlhost.Resolved_A11y_Node
// before: { ..., can_activate, is_toggle, is_menu_item }
// after:  { ..., can_activate, is_toggle, is_menu_item, masked_length: int }

// controls.Ui
// before: { ..., skin: Skin_State }
// after:  { ..., skin: Skin_State, masked_fields: []dagda.Masked_Field, n_masked_fields: int }
```

`controls.text_input` gained two trailing optional parameters with `false`
defaults (`masked := false, revealed := false`).

### Fix

Literals with **named fields** compile unchanged. Any **positional** literal
for `sdlhost.App`, `sdlhost.Text_Command_State`, `sdlhost.Resolved_A11y_Node`,
or `dagda.Frame` must append the trailing zero value (`nil`, `false`, or `0`),
or switch to named fields. Any exhaustive `switch` on
`sdlhost.Accessibility_State` must handle `.Secure`.

### Check

Build with the pinned compiler, then compare `--snap` PNG and `--tree` JSON
before and after on an app without masked fields: they are byte-identical.

## v0.18.0: System notifications, unread badge and window attention

### What changed

System notifications, unread badges and window attention ([Notifications](notifications.md), #348)
append one field at the end of `sdlhost.App` and one field at the end of
`sdlhost.Host`:

```odin
// before
sdlhost.App :: struct {
	/* ..., */ key_tips, menu_access_keys, skin_report: ^Skin_Report,
}
sdlhost.Host :: struct {
	/* ..., */ chrome_text_notes, surface_cache, canvas_shadow_count: int,
}
// after
sdlhost.App :: struct {
	/* ..., */ key_tips, menu_access_keys, skin_report: ^Skin_Report,
	on_notification: Notification_Handler,
}
sdlhost.Host :: struct {
	/* ..., */ chrome_text_notes, surface_cache, canvas_shadow_count: int,
	notifications: Notification_State,
}
```

Both zero values leave notifications, badges and attention inactive with zero
per-frame work; existing apps paint identically to v0.17.0. Three driver ops
(`notifications`, `notification-activate`, `notification-mode`) are registered
on both `sdlhost.run` and `sdlhost.run_multi`.

### Fix

Literals with named fields (`sdlhost.App{title = ..., canvas = ...}`) compile
unchanged. Any positional `App` or `Host` literal must name its fields or
append `, nil` / `, {}`.

### Check

Build with the pinned compiler and run
`SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/sdlhost -collection:dagda=.`
and `SDL_VIDEODRIVER=dummy python3 examples/notifications/tests/e2e_notifications.py`.

## v0.18.0: smooth images, asynchronous decode and `Cover` (#343)

### What changed

[Smooth images](smooth-images.md) (#343) append fields and one enum value
at the end; existing values keep their order and meaning, and an app that
sets none of the new options paints exactly as before (verified
byte-identical `--snap` PNG and `--tree` JSON for `counter`, `surfaces`,
`shapes`, `image-fills` and the controls gallery):

```odin
// Image_Source: before
{id, format, width, height, bytes, scale}
// Image_Source: after
{id, format, width, height, bytes, scale,
 sampling: Image_Sampling, async: bool, placeholder: dagda.Color,
 max_width, max_height: int}
// dagda.Image_Fit and Graphic.image_fit: before
enum {Stretch, Fit, Tile, Nine_Slice}
// after
enum {Stretch, Fit, Tile, Nine_Slice, Cover}
// sdlhost.App: two fields at the end
on_image: proc(user_data: rawptr, id: u64, width, height: int, ok: bool),
image_cache_max_bytes: i64,
```

The zero values are nearest sampling, synchronous decode, no placeholder,
no decode-time bound, no callback and the default cache cap
(`IMAGE_CACHE_DEFAULT_MAX_BYTES`, 256 MiB). The cap applies to every
decoded image; an app whose images together stay under 256 MiB never
sees an eviction. `image_fit_name(.Cover)` is `"cover"` in driver
surface reports.

## v0.18.0: URL scheme handling and single-instance apps on `App` and `Multi_App`

### What changed

URL scheme handling and single-instance apps ([URL schemes](url-scheme.md), #350)
appended four fields at the end of `sdlhost.App` and `sdlhost.Multi_App`:

```odin
// before
sdlhost.App :: struct {
    /* ..., */ key_tips: []Key_Tip, menu_access_keys: []Menu_Access_Key, skin_report: ^Skin_Report,
}
sdlhost.Multi_App :: struct {
    /* ..., */ on_window_closed, on_display_changed,
}

// after
sdlhost.App :: struct {
    /* ..., */ key_tips: []Key_Tip, menu_access_keys: []Menu_Access_Key, skin_report: ^Skin_Report,
    single_instance:    Single_Instance_Config,
    url_schemes:        []string,
    on_open_url:        Open_URL_Handler,
    on_second_instance: Second_Instance_Handler,
}
sdlhost.Multi_App :: struct {
    /* ..., */ on_window_closed, on_display_changed,
    single_instance:    Single_Instance_Config,
    url_schemes:        []string,
    on_open_url:        proc(user_data: rawptr, session: ^Window_Session, url: string),
    on_second_instance: proc(user_data: rawptr, session: ^Window_Session, args: []string),
}
```

Every new field defaults to its zero value (single-instance locking disabled,
no URL callbacks, zero per-frame overhead). Existing apps behave and paint
identically. Both `run` and `run_multi` also register the `"open-url"` driver
op (`Mutate` access).

### Fix

Literals with **named fields** compile unchanged. A **positional** `App` or
`Multi_App` literal must append four trailing zero values (`{}, nil, nil, nil`),
or switch to named fields.

### Check

Build with the pinned compiler, then compare `--snap` PNG and `--tree` JSON
before and after the upgrade: they are byte-identical for apps that leave the
new fields unset.

## v0.18.0: System tray (`App.tray` and `Multi_App.tray`)

### What changed

System tray and close-to-tray support ([System tray](tray.md), #349) appends
one optional pointer field at the end of `sdlhost.App` and `sdlhost.Multi_App`:

```odin
// before
sdlhost.App       :: struct { /* ..., */ key_tips, menu_access_keys, skin_report: ^Skin_Report }
sdlhost.Multi_App :: struct { /* ..., */ on_start, on_window_closed, on_display_changed }
// after
sdlhost.App       :: struct { /* ..., */ key_tips, menu_access_keys, skin_report: ^Skin_Report, tray: ^Tray_Config }
sdlhost.Multi_App :: struct { /* ..., */ on_start, on_window_closed, on_display_changed, tray: ^Tray_Config }
```

The zero value (`nil`) leaves tray support off with zero per-frame work and
keeps existing last-window-quit behavior unchanged. Close to tray is opt-in via
`Tray_Config.close_to_tray = true`. Both `run` and `run_multi` register a new
read-only `"tray"` driver op (`.Inspect` scope under `driver.Policy`).

### Fix

Named-field literals compile unchanged. A positional `App` or `Multi_App`
literal must name its fields or append `, nil`.

### Check

Build with the pinned compiler and run
`SDL_VIDEODRIVER=dummy python3 examples/tray/tests/e2e_tray.py`. Existing apps
that leave `tray == nil` write byte-identical `--snap` PNG and `--tree` JSON
output.

## v0.18.0: selectable read-only labels (#341)

### What changed

Opt-in selection and copy on read-only `.Label` elements ([Selectable read-only labels](label-selection.md), #341)
appended one field at the end of `dagda.Frame`, one field at the end of `sdlhost.App`,
and one value at the end of `sdlhost.Accessibility_State`:

```odin
// before
dagda.Frame               :: struct { /* ..., */ surface_reports: []Surface_Report }
sdlhost.App               :: struct { /* ..., */ skin_report: ^Skin_Report }
sdlhost.Accessibility_State :: enum { /* ..., */ Checked, Indeterminate, Disabled }
// after
dagda.Frame               :: struct { /* ..., */ surface_reports: []Surface_Report, selectable_text_targets: []Object_Id }
sdlhost.App               :: struct { /* ..., */ skin_report: ^Skin_Report, selectable_text_targets: []dagda.Object_Id }
sdlhost.Accessibility_State :: enum { /* ..., */ Checked, Indeterminate, Disabled, Selectable_Text }
```

Zero values leave every label non-selectable, with no change to rendering, driver JSON, or per-frame work.
Driver `inspect` adds `"selectable":true` only to elements listed in `selectable_text_targets`.

### Fix

Literals with **named fields** (`sdlhost.App{ ... }`) compile unchanged. Any **positional**
`dagda.Frame` or `sdlhost.App` literal needs a trailing `nil` (or switch to named fields).
An exhaustive `switch` on `sdlhost.Accessibility_State` needs a `.Selectable_Text` case.

### Check

Build with the pinned compiler and compare `--snap` PNG and `--tree` JSON before and after
the upgrade on an app with no selectable labels: both are byte-identical.

## v0.18.0: app updates and `App.updater`

### What changed

App updates ([App updates](updates.md), #353) add a package,
`dagda:dagda/update`, and append one field at the end of `sdlhost.App`:

```odin
// before
sdlhost.App :: struct {
	title, width, height, user_data, view, canvas, handle, ...,
	key_tips, menu_access_keys, skin_report: ^Skin_Report,
}
// after
sdlhost.App :: struct {
	title, width, height, user_data, view, canvas, handle, ...,
	key_tips, menu_access_keys, skin_report: ^Skin_Report,
	updater: ^update.Updater,
}
```

`nil`, the zero value, leaves the app as it was: nothing checks for
updates, nothing is woken, and the window paints exactly as in v0.17.0.
The driver gains two ops, `update` and `update-action`, which reply
`Update_Unavailable` when `updater` is nil. `scripts/dagda-package.py`
gains `--update` on the platform commands and the `update-keygen`,
`update-manifest`, `update-fragment` and `update-verify` commands; its
existing commands and outputs are unchanged without `--update`.

### Fix

Nothing, for apps that build `App` with named fields (the usual
`sdlhost.App{title = ..., ...}`). A positional `App` literal must name its
fields or append `, nil`.

### Check

Build with the pinned compiler and run
`SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/sdlhost -collection:dagda=.`.

## v0.18.0: colour emoji in text

Labels, editable fields, styled text and host menus automatically use the
installed Apple Color Emoji, Segoe UI Emoji or Noto Color Emoji face.
The font supplies the sequence artwork. Text opacity applies to the
artwork, and an explicit text presentation selector (VS15) keeps the
ordinary shaping path.

`sdlhost.Cached_Glyph` appends a straight-alpha `rgba: []u8` field.
Code that constructs cache entries positionally can use a named literal
or append the empty colour buffer:

```odin
// before
sdlhost.Cached_Glyph{w, h, bx, by, advance, alpha, tex, renderer}
// after
sdlhost.Cached_Glyph{w, h, bx, by, advance, alpha, tex, renderer, nil}

## v0.18.0: Popovers (`App.popovers`, `App.on_popover`, `Frame.popovers`)

### What changed

[Popovers](popovers.md) (#346) append two fields at the end of
`sdlhost.App` and one at the end of `dagda.Frame`:

```odin
// before
sdlhost.App :: struct {
	..., button_styles, key_tips, menu_access_keys, skin_report,
}
dagda.Frame :: struct {
	..., spelling, source_locations, shadows, surface_reports,
}
// after
sdlhost.App :: struct {
	..., button_styles, key_tips, menu_access_keys, skin_report,
	popovers:   []dagda.Popover,
	on_popover: Popover_Handler,
}
dagda.Frame :: struct {
	..., spelling, source_locations, shadows, surface_reports,
	popovers: []Popover_Entry,
}
```

Both zero values show no popover. An app that lists none paints, inspects
and behaves exactly as before: its frame is the builder's, and `inspect`
gains no keys.

### Fix

Apps that name their `App` fields (all the examples do) compile unchanged.
A positional `App` or `Frame` literal must name its fields or append the new
ones.

### Check

Build with the pinned compiler and run
`SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/sdlhost -collection:dagda=.`.

## v0.18.0: variable-height virtual lists and scrollbar palette fields (#340)

### What changed

Variable-height virtual lists, bottom pinning, prepend anchoring, aligned
jump-to-row, and palette-driven scrollbar colours (#340) appended fields at
the end of three structs:

```odin
// before
dagda.Virtual_List_Spec :: struct {
	row_count:       int,
	row_height:      f32,
	first_row_id:    Object_Id,
	has_row_ids:     bool,
	row_index_of:    Virtual_Row_Lookup_Proc,
	row_lookup_data: rawptr,
}
dagda.Resolved_Scroll_Container :: struct {
	id, role, viewport_canvas, viewport_window, content_size, offset, max_offset, virtual_list, visible_rows,
}
dagda.Palette :: struct {
	/* ..., */
	chrome_bar_surface, chrome_popup_surface, chrome_highlight_surface: Maybe(Surface),
}

// after
dagda.Virtual_List_Spec :: struct {
	row_count:            int,
	row_height:           f32,
	first_row_id:         Object_Id,
	has_row_ids:          bool,
	row_index_of:         Virtual_Row_Lookup_Proc,
	row_lookup_data:      rawptr,
	row_id_of:            Virtual_Row_Id_Proc,
	estimated_row_height: f32,
	row_heights:          []f32,
	measure_row:          Virtual_Row_Measure_Proc,
	measure_data:         rawptr,
	pin_to_bottom:        bool,
	anchor_on_prepend:    bool,
}
dagda.Resolved_Scroll_Container :: struct {
	id, role, viewport_canvas, viewport_window, content_size, offset, max_offset, virtual_list, visible_rows,
	pinned:               bool,
	first_visible_row_id: Object_Id,
	last_visible_row_id:  Object_Id,
	has_visible_row_ids:  bool,
}
dagda.Palette :: struct {
	/* ..., */
	chrome_bar_surface, chrome_popup_surface, chrome_highlight_surface: Maybe(Surface),
	scrollbar_track:        Maybe(Color),
	scrollbar_thumb:        Maybe(Color),
	scrollbar_thumb_active: Maybe(Color),
}
```

All new fields default to zero / `nil` / `false`:
- Fixed-height `Virtual_List_Spec` apps behave and paint byte-identically.
- Apps without `App.palette` under a dark or headless appearance keep the
  original scrollbar colours; apps using `controls.palette_of` or setting
  `App.palette` automatically theme scrollbars from tokens / palette fields.
- Driver `{"op":"scroll"}` responses now include `"pinned"` (boolean) and,
  for virtual lists with visible rows, `"first_visible_row_id"` and
  `"last_visible_row_id"`. Driver `{"op":"scroll-into-view"}` accepts an
  optional `"align"` (`"nearest"`, `"top"`, `"center"` / `"centre"`,
  `"bottom"`).

### Fix

Literals with **named fields** compile unchanged. A **positional**
`Virtual_List_Spec`, `Resolved_Scroll_Container`, or `Palette` literal no
longer compiles; switch to named fields or append trailing zero values.

### Check

Build with the pinned compiler and run:

```sh
SDL_VIDEODRIVER=dummy python3 examples/virtual-list/tests/e2e_virtual_list.py
SDL_VIDEODRIVER=dummy python3 examples/variable-virtual-list/tests/e2e_variable_virtual_list.py
```

## v0.18.0: Text measurement API and `Font.measure_cache`

### What changed

The public text measurement API ([Text Measurement](text-measurement.md), #339)
appends one field at the end of `sdlhost.Font`:

```odin
// before
sdlhost.Font :: struct {
	paragraph_cache, allocator, lib, face, loaded, font_path, current_px,
	styled_faces, fallbacks, glyphs, shaper, families, family_misses,
	registered, system_families, follow_desktop,
}
// after
sdlhost.Font :: struct {
	paragraph_cache, allocator, lib, face, loaded, font_path, current_px,
	styled_faces, fallbacks, glyphs, shaper, families, family_misses,
	registered, system_families, follow_desktop,
	measure_cache: Text_Measure_Cache,
}
```

The zero value is empty and allocates nothing until `measure_text*` or
`measure_canvas_element*` is called; `font_clear_metrics` and `font_destroy`
clear and free it automatically. Existing apps that do not call the new
procedures paint identically to v0.17.0.

### Fix

`Font` is normally zero-initialized (`font: sdlhost.Font`) and initialized with
`font_init` / `font_init_with_paths`, which compiles unchanged. Any positional
`Font` literal must name its fields or append `, {}`.

### Check

Build with the pinned compiler and run `SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/sdlhost -collection:dagda=.`.

## v0.17.0: `Key_Tip.level` and `Key_Tip.opens`

### What changed

KeyTip levels ([KeyTips](keytips.md#levels-a-tip-that-opens-more-tips), #322)
added two fields at the end of `sdlhost.Key_Tip`:

```odin
// before
sdlhost.Key_Tip :: struct { id, keys, action, arg }
// after
sdlhost.Key_Tip :: struct { id, keys, action, arg, level: int, opens: int }
```

Both default to 0, and a table that sets neither behaves as before: one
level, and completing a tip leaves KeyTip mode.

The `hints` driver op and the `hint-type` reply gain a `"level"` key.
`hint-type` no longer answers `Hint_Extra_Keys` for keys that follow a tip
with `opens`; it types them at the level that tip opens.

### Fix

Literals with **named fields** (`{id = ID_BOLD, keys = "HB"}`) compile
unchanged. A **positional** `Key_Tip` literal no longer compiles; name its
fields, or add `, 0, 0`.

### Check

Build with the pinned compiler, then tap Alt (Ctrl+F2 on macOS) and type a
tip, or run `dagda-client <sock> hint-type --open <keys>`.

## v0.17.0: drop shadow fields on `Graphic`, `Palette` and `Frame`

### What changed

Drop shadows ([Drop shadows](shadows.md), #310) added one field at the end
of each of these structs:

```odin
// before
sdlhost.Graphic :: struct { id, fill, stroke, stroke_width, corner_radius, start, end, image_id, image_fit, dash_length, dash_gap }
dagda.Palette   :: struct { /* ..., */ button_disabled_fill, button_disabled_border, button_disabled_text: Maybe(Color) }
dagda.Frame     :: struct { /* ..., */ source_locations }
driver.Element_View :: struct { clip, drawn, drawn_pixels, visible }
// after
sdlhost.Graphic :: struct { id, fill, stroke, stroke_width, corner_radius, start, end, image_id, image_fit, dash_length, dash_gap, shadow: dagda.Shadow }
dagda.Palette   :: struct { /* ..., */ button_disabled_text: Maybe(Color), popup_shadow: Maybe(Shadow) }
dagda.Frame     :: struct { /* ..., */ source_locations, shadows: []Element_Shadow }
driver.Element_View :: struct { clip, drawn, drawn_pixels, visible, clip_pixels: Pixel_Rect }
```

The zero values paint no shadow: a `Shadow` whose colour has alpha 0, and
a `nil` `popup_shadow`. `Frame.shadows` is filled by the host; `inspect` and
`tree` add a `"shadow"` key only to elements that have one.

### The compile error

Literals with **named fields** compile unchanged. A **positional**
`Graphic` literal must list every field, so it stops compiling:

```text
main.odin(12:3) Error: Too few values in structure literal, expected 12, got 11
```

### Fix

Name the fields, or append one trailing zero value (`{}`) for no shadow:

```odin
// before: {id, fill, stroke, width, radius, start, end, image_id, fit, dash, gap}
{2, {255, 255, 255, 255}, {}, 0, 18, {}, {}, 0, .Stretch, 0, 0},
// after:  {id, fill, stroke, width, radius, start, end, image_id, fit, dash, gap, shadow}
{2, {255, 255, 255, 255}, {}, 0, 18, {}, {}, 0, .Stretch, 0, 0, {}},
// or, named:
{id = 2, fill = {255, 255, 255, 255}, corner_radius = 18},
```

### Check

Build with the pinned compiler, then compare a `--snap` from before and
after the upgrade: they are byte-identical until the app sets a shadow.
Existing `capture <id>` crops are unchanged; `capture <id> --shadow` is new.

## v0.17.0: `Graphic` image-fill fields, `image_fit` values and `Image_Source.scale`

### What changed

Tile and nine-slice image fills ([Image fills](image-fills.md), #311)
append fields and enum values at the end, after the
`shadow` field from #310; existing values keep their
order and meaning, and an app that sets none of the new options paints
exactly as before (verified byte-identical `--snap` output):

```odin
// Graphic: before
{id, fill, stroke, stroke_width, corner_radius, start, end, image_id, image_fit,
 dash_length, dash_gap, shadow}
// Graphic: after
{id, fill, stroke, stroke_width, corner_radius, start, end, image_id, image_fit,
 dash_length, dash_gap, shadow, slice_left, slice_top, slice_right, slice_bottom,
 slice_tile_center}
// image_fit: before
enum {Stretch, Fit}
// image_fit: after
enum {Stretch, Fit, Tile, Nine_Slice}
// Image_Source: before
{id, format, width, height, bytes}
// Image_Source: after
{id, format, width, height, bytes, scale}
```

`Image_Source.scale` is pixels per logical point: zero (unset) means 1,
and 2 declares an @2x asset. `Graphic.slice_*` are nine-slice insets in
image pixels, and `slice_tile_center` tiles the centre instead of
stretching it.

### Fix

A literal with **named fields** compiles unchanged. A **positional**
literal must append the new trailing values: five zeros for `Graphic`
(the zero slice fields keep nine-slice off until `image_fit` is set)
and one trailing zero for `Image_Source` (scale 1), or switch to named
fields.

### Check

Build with the pinned compiler, then compare a `--snap` PNG from before
and after the upgrade: it should be byte-identical for apps that use
only `Stretch`/`Fit` and the default scale.

## v0.17.0: `Button_Style` surfaces and `Graphic.surface`

### What changed

Surfaces ([Surfaces](surfaces.md), #312) appended fields. Earlier fields
keep their order. The zero value of each new field paints what it painted
before.

```odin
Button_Style :: struct {
    /* fill … disabled_text, unchanged, */
    surface, hover_surface, pressed_surface, disabled_surface: Maybe(Surface),
    pressed_offset: Maybe(Point),
}
Graphic :: struct {
    /* … dash_length, dash_gap, shadow, slice_left … slice_tile_center, unchanged, */
    surface: Maybe(dagda.Surface),
}
```

`Frame` gained `surface_reports` as its last field. The host fills it.
An app does not.

`Surface`, `Bevel`, `Bevel_Kind`, `Surface_State` and `Surface_Report`
are new types. `Surface` gained `image` and then `shadow` after `bevel`
during this release, with the new types `Image_Fit` and `Surface_Image`
(see `Surface.shadow` below):

```odin
Surface :: struct {
    color:    Color,
    gradient: Maybe(Gradient),
    bevel:    Maybe(Bevel),
    image:    Maybe(Surface_Image),
    shadow:   Maybe(Shadow),
}
```

### The compile error

A literal with **named fields** compiles unchanged. A **positional**
literal must list the new tail:

```text
Error: Too few values in structure literal
```

A positional `Graphic` that already ends with the shadow and the five
image-fill values gains one more value, `nil`. A positional `Button_Style` that listed every
field through `disabled_text` gains five `nil`s. A positional `Surface`
written against an earlier v0.17.0 build gains two more `nil`s, for
`image` and `shadow`.

```odin
// Graphic, before: {id, fill, stroke, width, radius, start, end, image_id, fit, 0, 0, {}, 0, 0, 0, 0, false}
// Graphic, after:  {id, fill, stroke, width, radius, start, end, image_id, fit, 0, 0, {}, 0, 0, 0, 0, false, nil}
// Surface, before: {color, gradient, bevel}
// Surface, after:  {color, gradient, bevel, nil, nil}
```

### Fix

Name the fields, as the examples do. Nothing paints differently until
the app sets a surface or a pressed offset.

### Check

A `--snap` of an app that sets none of the new fields is byte-identical
to the same app before this change.

## v0.17.0: `Surface.shadow`

### What changed

`Surface` gained `shadow: Maybe(Shadow)` after `image` (#312), so it is
the last field. A nil shadow
paints nothing. On a canvas shape it does not hide `Graphic.shadow`.
An explicit `Shadow`, including one with alpha 0, replaces
`Graphic.shadow`.

`Frame.shadows` now also lists a button's active surface shadow, and a
graphic's surface shadow when that shadow is set. `inspect` writes the
same `shadow` object on the element and, when the surface paints one,
inside `surface`.

### The compile error

A literal with **named fields** compiles unchanged. A **positional**
`Surface` that listed `color`, `gradient` and `bevel` must append two
`nil`s, for `image` and `shadow`: `{color, gradient, bevel, nil, nil}`.

### Fix

Name the fields. Nothing paints differently until the app sets a shadow.

### Check

A `--snap` PNG and a `--tree` JSON of an app that sets no `Surface.shadow`
are byte-identical to the same app before this change.

## v0.17.0: skins: `Tokens.surfaces`, `App.skin_report` and verify configs

### What changed

[Skins](skins.md) (#314) appended one field to each of two structs and
added skins to `dagda verify`'s report:

```odin
// before
controls.Tokens :: struct { scheme, scale, sheet, /* … */ indent: f32, high_contrast: bool }
sdlhost.App     :: struct { /* … */ key_tips: []Key_Tip, menu_access_keys: []Menu_Access_Key }
// after
controls.Tokens :: struct { scheme, scale, sheet, /* … */ indent: f32, high_contrast: bool, surfaces: Token_Surfaces }
sdlhost.App     :: struct { /* … */ key_tips: []Key_Tip, menu_access_keys: []Menu_Access_Key, skin_report: ^Skin_Report }
```

`tokens()` leaves every `Token_Surfaces` field `nil`, and a `nil` role
surface paints the flat colour token exactly as before. `controls.attach`
now also sets `App.skin_report`. The host writes it to `audit.json` only
once the app has given the `Ui` a skin with `controls.set_skins`.

`controls.Ui` gained a `skin` field: the borrowed `[]Skin` from
`set_skins`, the selection and the report. It is set up by `ui_init`, so
an app that gives no skins sees no difference. `set_skins` borrows the
table (like every App table): keep it in the app's struct while the `Ui`
uses it.

For an app that gives the `Ui` skins, `dagda verify` runs each configuration
once per skin. Its run directories start with the skin
(`flat-light-w360-t1`), and each config in `report.json` has `"skin"`. An
app without skins keeps its directory names and configs.

### The compile error

A literal with **named fields** compiles unchanged. A **positional**
`Tokens` literal (unusual: build one with `tokens()` and change fields)
must append `{}` for `surfaces`:

```text
Error: Too few values in structure literal
```

### Fix

Name the fields, or start from `controls.tokens(scheme)`. Code that reads
verify's run directories by name should read `runs[].log` (or `capture`)
from `report.json` instead.

### Check

A `--snap` PNG, a `--tree` JSON and the final frame's `audit.json` of an
app that gives the `Ui` no skin are byte-identical to the same app before this
change (checked for `examples/counter`, every `examples/controls-gallery`
entry in both themes at scale 1 and 2, and `examples/surfaces`).

## v0.17.0: chrome surfaces on `Palette`, and `Surface_Report.chrome`

### What changed

Host chrome can paint with surfaces ([Themed host chrome](host-chrome.md#surfaces-on-host-chrome-313), #313).
`Palette` gained three fields after `popup_shadow`, and `Surface_Report`
one field after `surface`:

```odin
// before
dagda.Palette        :: struct { /* ..., */ button_disabled_text: Maybe(Color), popup_shadow: Maybe(Shadow) }
dagda.Surface_Report :: struct { id, state, pressed_offset, has_surface, surface }
// after
dagda.Palette        :: struct { /* ..., */ button_disabled_text: Maybe(Color), popup_shadow: Maybe(Shadow),
                                 chrome_bar_surface, chrome_popup_surface, chrome_highlight_surface: Maybe(Surface) }
dagda.Surface_Report :: struct { id, state, pressed_offset, has_surface, surface, chrome: Chrome_Surface_Slot }
```

`Chrome_Surface_Slot` (`None`, `Bar`, `Popup`, `Highlight`) is new. A nil
surface paints the flat chrome colour exactly as before. The host fills
`Surface_Report`; an app does not.

### The compile error

A literal with **named fields** compiles unchanged. A **positional**
`Palette` literal must append three `nil`s.

`Palette` now holds a `Surface`, whose gradient stops are a slice, so
two palettes can no longer be compared with `==` (the same is already
true of `Button_Style`):

```text
Error: Cannot compare expression. Type 'Palette' is not simply comparable, so operator '==' is not defined for it.
```

`testing.expect_value(t, a, b)` on two palettes fails the same way, with
a `where` clause error.

### Fix

Name the `Palette` fields. Compare palettes field by field, or compare
`fmt.tprint(a) == fmt.tprint(b)` in a test.

### Check

A `--snap` PNG and a `--tree` JSON of an app that sets no chrome surface
are byte-identical to the same app before this change, with any menu,
list, picker, tooltip, KeyTips or the command palette open.

## v0.14.0: editable fields' context menus act where they open

### What changed

A `Context_Menu` bound to an editable field now acts where it was opened
([Editable fields](object-context-menus.md#editable-fields), #276):

- A right-click in the **focused** field moves the caret to the click,
  unless the click is inside the selection. Before, the caret stayed where
  it was.
- Shift+F10 and the Menu key open the field's menu just below the caret.
  Before, it opened at the field's lower-left corner.
- On a misspelled word of a spell-checked field with its own menu, one menu
  opens: the spelling rows, then the field's items. Before, the spelling
  menu opened alone and the field's items were out of reach.

- A right-click on a spell-checked field **without** text focus gives it
  focus and the caret on any word. Before, only a misspelled word did.
- No right-click opens the menu of the composing field, or of any
  spell-checked field, during an IME composition.

Editable fields that are neither spell-checked nor in the new
`App.context_menu_focus_targets` (slide rows) keep their behaviour: their
menu opens without moving focus, caret or composition.

### Fix

Nothing to change for a menu whose commands act on the caret or the
selection: they now act on the spot the person clicked. An app that reads
the caret to find the clicked word can use
`sdlhost.current_context_menu_text()` instead.

### Check

Run `examples/field-menu/tests/e2e_field_menu.py`, or right-click a word
in one of your fields and check where Cut or Bold acts.

## v0.10.0: new fields on `Element`, `Canvas_Element`, `Button_Style` and `Palette`

### What changed

Disabled buttons ([Disabled buttons](disabled-buttons.md), #243) added
fields at the end of four structs:

```odin
Element :: struct { info, kind, text, disabled: bool }
Canvas_Element :: struct { info, kind, text, bounds, disabled: bool }
Button_Style :: struct { /* ..., */ disabled_fill, disabled_border, disabled_text: Maybe(Color) }
Palette :: struct { /* ..., */ button_disabled_fill, button_disabled_border, button_disabled_text: Maybe(Color) }
```

The zero value of each new field keeps the old behaviour: `disabled`
is `false` and a `nil` colour keeps the default.

### The compile error

A literal with **named fields** compiles unchanged. A **positional**
literal (values without field names) must give every field, so it stops
compiling:

```text
main.odin(11:56) Error: Too few values in structure literal, expected 5, got 4
	{{1, "doc.title"}, .Label, "Hello", {20, 30, 200, 40}},
```

### Fix: name the fields

```odin
// before
{{1, "doc.title"}, .Label, "Hello", {20, 30, 200, 40}},
// after
{info = {1, "doc.title"}, kind = .Label, text = "Hello", bounds = {20, 30, 200, 40}},
```

Named literals keep compiling when later releases add fields. `Canvas`,
`View` and `Object_Info` did not change, so positional literals of those
still compile.

### Check the upgrade

1. Build with the pinned compiler. The `Too few values in structure
   literal` errors should be gone.
2. Nothing paints or behaves differently until the app sets `disabled`.
   A `--snap` from before and after the upgrade is byte-identical.

## v0.10.0: `dagda.Label_Style.inset`

### What changed

`dagda.Label_Style` has a new last field, `inset: Maybe(f32)`, the
horizontal gap between a read-only label's sides and its text
([label-inset](../examples/label-inset/)). Omitted, labels paint, measure
and verify exactly as before.

### The compile error

Only a positional literal that lists all five earlier fields stops
compiling:

```text
main.odin(4:69) Error: Too few values in structure literal, expected 6, got 5
```

### Fix

Name the fields (`{box = .None, font_size = 16}`), as the documented
examples do, or add a sixth value, `nil`, for the omitted inset. Keyed
literals need no change.

## v0.10.0: `sdlhost.Graphic` dash fields

`sdlhost.Graphic` has two new last members, `dash_length` and `dash_gap`
([Dashed strokes](dashed-strokes.md)). The existing fields keep their
order and meaning. Named-field literals are unaffected and simply gain
an optional dashed stroke. Positional `Graphic` literals stop compiling
(the literal must list every field): append two trailing zero values to
keep the solid stroke, or switch to named fields.

```odin
// before: {id, fill, stroke, width, radius, start, end, image_id, fit}
// after:  {id, fill, stroke, width, radius, start, end, image_id, fit, 0, 0}
```

## v0.9.0: `sdlhost.Text_Edit_Source.Spelling`

### What changed

`sdlhost.Text_Edit_Source`, the `source` of the `Text_Edit_Proposal` that
`App.on_text_before_commit` receives, has a new last member, `.Spelling`:

```odin
Text_Edit_Source :: enum { Typing, IME_Commit, Return, Tab, Shift_Tab, Paste, Cut, Backspace, Delete, Spelling }
```

A proposal with `.Spelling` is a suggestion chosen from the spelling menu
([Spell checking](spelling.md)). `range_start` and `range_end` cover the
misspelled word, and `inserted_text` is the replacement. It is an ordinary
replacement of one word, like a paste over a selection. It arrives only
for fields listed in `App.spell_check.targets`, so an app that does not
turn spell checking on never receives it. The existing members keep their
values, and `.Spelling` is 9.

### The compile error

A `switch` over the source without `#partial` must list every member, so
it stops compiling when only the Dagda pin changes:

```text
main.odin(120:2) Unhandled switch case: Spelling	Suggestion: Was '#partial switch' wanted?
```

### Fix: accept it as an ordinary edit

Add `.Spelling` to the case that handles ordinary insertions and
deletions. This is all a pin-only upgrade needs. `examples/bullet-text`
does this:

```odin
switch proposal.source {
case .Return:
	// ...
case .Typing, .IME_Commit, .Paste, .Cut, .Backspace, .Delete, .Spelling:
	return {kind = .Accept}
}
```

An app can still refuse or rewrite the replacement like any other edit,
for example to keep a field's length limit. A refused replacement leaves
the text and the word's underline as they were.

### Check the upgrade

1. Build with the pinned compiler. The `Unhandled switch case: Spelling`
   error should be gone.
2. If the app turns on spell checking, choose a suggestion through the
   real input path. With `--control-stdin`, put the caret in a misspelled
   word, then send `key shift+f10` and `key enter`. Or follow
   `examples/spell-check/tests/e2e_spell_check.py`. The proposal arrives
   with source `.Spelling`.

## v0.5.0: `sdlhost.Key.Enter`

### What changed

`sdlhost.Key` has a new last member, `.Enter`:

```odin
Key :: enum { Left, Right, Escape, Space, PageUp, PageDown, Home, End, Up, Down, Delete, Enter }
```

Return and keypad Enter both arrive as `.Enter`. They reach `App.on_key`
only when nothing described in [When `on_key` receives
Enter](#when-on_key-receives-enter) uses them first. The existing members
keep their values, and `.Enter` is 11. The enum is the same in v0.5.1 and
v0.6.0.

### The compile error

In Odin, a `switch` over an enum without `#partial` must list every
member. A handler written for v0.4 therefore stops compiling when only
the Dagda pin changes:

```odin
handled :: proc(k: sdlhost.Key) -> bool {
    switch k {
    case .Left, .Right, .Escape, .Space, .PageUp, .PageDown, .Home, .End, .Up, .Down, .Delete: return true
    }
    return false
}
```

```text
main.odin(6:5) Unhandled switch case: Enter	Suggestion: Was '#partial switch' wanted?
```

### Fix: decline Enter

Add an `.Enter` case that returns `false`. This is all a pin-only upgrade
needs. It keeps the v0.4 behaviour, because no Dagda key handling runs
after `App.on_key` declines Enter. Scrolling containers use only the
arrows, Page Up, Page Down, Home and End.

```odin
handled :: proc(k: sdlhost.Key) -> bool {
	switch k {
	case .Left, .Right, .Escape, .Space, .PageUp, .PageDown, .Home, .End, .Up, .Down, .Delete:
		return true
	case .Enter:
		return false // new in v0.5.0; declining keeps the v0.4 behaviour
	}
	return false
}
```

Apply the same change to every exhaustive `switch` over `sdlhost.Key`. If
a callback passes the key to helpers, each helper with its own `switch`
needs it too.

`#partial switch` also compiles. It routes `.Enter` to the code after the
switch, so check what that code returns. It also turns off the compiler
check for any key added later. Use it only if you prefer that trade-off.

### Optional: use Enter

To make Enter do something, such as opening the selected slide, handle it
and return `true`. `repeat` is true for key-repeat events. `mods` holds
the modifiers, so Shift+Enter and Ctrl+Enter can be told apart from plain
Enter:

```odin
on_key :: proc(data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	s := (^State)(data)
	switch key {
	case .Left, .Right, .Escape, .Space, .PageUp, .PageDown, .Home, .End, .Up, .Down, .Delete:
		return false // ... existing navigation ...
	case .Enter:
		if repeat || mods != {} || s.selected == 0 {
			return false
		}
		s.opened = s.selected
		return true
	}
	return false
}
```

[examples/slide-sorter-input](../examples/slide-sorter-input/main.odin)
opens a selected thumbnail this way. Its end-to-end test drives it through
real key input.

### When `on_key` receives Enter

On each key press, the host offers Enter to the following in order. The
first one that uses it consumes it, and `App.on_key` is never called:

1. **An open dropdown list or colour picker.** Enter chooses the
   highlighted entry or commits the draft. See
   [dropdowns](dropdowns.md#while-the-list-is-open) and
   [colour pickers](color-picker.md#input).
2. **An open menu.** Enter runs the highlighted command, or opens a
   submenu ([submenus](submenus.md)).
3. **A dropdown or colour picker control with keyboard focus.** Plain
   Enter opens a list dropdown or a colour picker. In an editable
   dropdown, it submits the typed text as `.Text`.
4. **A focused text field.** During an IME composition, Enter belongs to
   the composition. In a multiline field, Enter and Shift+Enter insert a
   newline through the normal commit path (`App.on_text_before_commit`,
   then `text_edit.on_commit`). Ctrl, Alt or Cmd/Super+Enter inserts
   nothing. A single-line field consumes Enter without changing its text.
   In every case, nothing reaches `on_key`.
5. **A button or toggle button with keyboard focus** (any element with
   the `.Activate` action). Enter activates it through `App.handle` with
   `.Activate` and origin `.Local`, with or without modifiers. The element
   still owns Enter when the key repeats (no second activation) and when
   `handle` declines.
6. **Otherwise, `App.on_key(.Enter, mods, repeat)`.**

Keyboard focus is not pointer focus. Clicking a button runs it but does
not give it keyboard focus, so Enter after a click still reaches
`on_key`. A button gets keyboard focus from Tab or Shift+Tab, or from an
accessibility client. A press that opens a dropdown or colour picker
also gives that control keyboard focus. It keeps that focus until one of these happens:

- Tab moves on, or moves into a text field.
- The person clicks into an editable field.
- A rebuild removes the button or its `.Activate` action.

Clicking a canvas element or another button does not move keyboard
focus. After someone tabs to a toolbar button and then clicks a
thumbnail, Enter still activates the toolbar button.

### Check the upgrade

1. Build with the pinned compiler. The `Unhandled switch case: Enter`
   error should be gone.
2. Send Enter through the real input path. With `--control-stdin`, write
   `key enter` (Return) or `key kp_enter` (keypad Enter) to the app's
   stdin. In a [script](scripts.md), use a `key` step named `enter` or
   `kp_enter`.
3. Confirm the key does what the list above says for that focus state.
   The host's own checks are in `dagda/sdlhost/click_enter_test.odin`.

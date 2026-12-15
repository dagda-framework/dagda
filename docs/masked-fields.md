# Masked password fields

Masked fields hide secrets such as passwords while preserving standard single-line editing, selection, scrolling, paste, and an app-controlled reveal toggle.

## Declaring a masked field

List each secret field in `App.masked_fields` (borrowed for the run like `App.editable_text_targets` and refreshed in the host-thread builder):

```odin
masked: [1]dagda.Masked_Field
// in builder:
s.masked[0] = {id = PASS_FIELD_ID, revealed = s.revealed}
// in App:
app.masked_fields = s.masked[:]
```

Apps using `dagda/controls` can pass `masked = true, revealed = s.revealed` to `controls.text_input`.

While `revealed` is `false`, the host draws one bullet (`•`, U+2022) per Unicode grapheme cluster instead of the committed text. Caret placement, click and drag selection, horizontal scrolling, and arrow movement operate on the bullet geometry while keeping `Text_Session` offsets aligned to the committed text's grapheme boundaries.

Setting `revealed = true` lets the app show the characters on screen (for example from a Show/Hide toggle button) while keeping every non-visual safeguard active: copy/cut stay disabled, accessibility stays secure, macOS secure input stays on while focused, and driver, trace, and `dagda verify` outputs never include plain text.

## Clipboard, word navigation, and spell checking

- **Copy (`Primary+C`) and Cut (`Primary+X`)** are disabled on masked fields (including via `sdlhost.invoke_text_command`). `sdlhost.current_text_command_state().masked` reports `true` so menus and toolbars can disable Copy and Cut controls.
- **Paste (`Primary+V`)** and **Select All (`Primary+A`)** remain enabled.
- **Word movement and word deletion** jump to the start or end of the field while hidden so spaces or punctuation do not leak word boundaries.
- **Spell checking** is always disabled on masked fields, even if the ID also appears in `App.spell_check.targets`.
- **Single-line only**: masked fields stay single-line and ignore multiline or rich-text spans while hidden.
- **No inline links or images**: `App.text_links` and `App.inline_images` entries on a masked field are dropped (hidden or revealed), so it has no link roles, no atomic mentions and no image runs ([styled-text.md](styled-text.md)).

## IME behavior per platform

When a masked field gains focus (or switches between hidden and revealed), the host calls `SDL_StartTextInputWithProperties` with:
- `SDL_PROP_TEXTINPUT_TYPE_NUMBER` = `SDL_TEXTINPUT_TYPE_TEXT_PASSWORD_HIDDEN` (or `SDL_TEXTINPUT_TYPE_TEXT_PASSWORD_VISIBLE` when revealed),
- `SDL_PROP_TEXTINPUT_AUTOCORRECT_BOOLEAN` = `false`,
- `SDL_PROP_TEXTINPUT_CAPITALIZATION_NUMBER` = `SDL_CAPITALIZE_NONE`.

Per platform:

- **macOS**: Carbon's `EnableSecureEventInput()` is turned on while the masked field has focus in the active Cocoa window, and balanced with `DisableSecureEventInput()` on blur, focus switch, window focus loss, or teardown. macOS restricts third-party input methods and blocks keystroke snooping while secure input is active. Any composition preedit that still arrives (such as dead keys or injected test preedits) is drawn masked as bullets while hidden.
- **Linux**: SDL3 conveys the password input type (`TEXT_PASSWORD_HIDDEN` / `TEXT_PASSWORD_VISIBLE`) and disables autocorrect for Wayland `zwp_text_input_v3` / IBus. Any composition preedit that arrives renders masked as bullets while hidden.
- **Windows**: SDL3 conveys the password input type and disables autocorrect. Any composition preedit that arrives renders masked as bullets while hidden.

## Leak prevention

- **Driver (`inspect` and `tree`)**: masked elements report `"text":""`, `"masked":true`, `"text_length":<grapheme count>`, and `"revealed":true|false`. Spelling and highlight text slices are omitted, and `dagda.accessible_name` never falls back to `el.text`.
- **Accessibility**:
  - Platform-neutral state adds `.Secure` (`"secure"` in `audit.json`), keeps `Resolved_A11y_Node.value == ""`, and stores only `masked_length`.
  - **macOS (NSAccessibility)**: `AXRole` is `AXTextField`, `AXSubrole` is `AXSecureTextField`, and `AXValue` / `AXSelectedText` / range text getters return bullets only. `AXValueChanged` posts without `AXTextChangeValues` typing-echo payloads.
  - **Linux (AT-SPI2)**: role is `ATSPI_ROLE_PASSWORD_TEXT` (`40`, `"password text"`), text getters and `TextChanged` signals expose bullets only.
  - **Windows (UI Automation)**: `UIA_IsPasswordPropertyId` (`30019`) is `true`, and `Value` / `Text` patterns expose bullets only.
- **Traces (`--trace` and `DAGDA_EDIT_TRACE`)**: while a masked field is focused, character-producing `key_down`/`key_up`, `text`, and `preedit` input records, `commit` callback records, driver `input`/`preview`/`commit` requests targeting it, and `--script` `text`/`preedit`/character-`key` steps are redacted to `"[redacted]"` (with `text_length` where applicable). `DAGDA_EDIT_TRACE` writes `redacted` instead of hex bytes.
- **`dagda verify` and `--final-frame`**: `audit.json`, `tree.json`, `report.json`, and `summary.txt` never contain the field's plain text; `audit.json` reports `"text":""`, `"masked":true`, `"text_length":N`, `"revealed":...`, and `"secure"` in `a11y.states`.
- **In-window inspector (`DAGDA_INSPECTOR=true`)**: displays `(masked, N characters)` instead of plain text.

## Example

See [examples/masked-fields/main.odin](../examples/masked-fields/main.odin) and [examples/masked-fields/tests/e2e_masked_fields.py](../examples/masked-fields/tests/e2e_masked_fields.py).

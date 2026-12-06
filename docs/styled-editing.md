# Editing across style boundaries

Issue #102. An app with styled text owns the spans, paragraph attributes, typing style, persisted content and undo history. Dagda owns the editing session: the live selection, each edit's replaced range and inserted text, the commit, and the composition lifecycle. It also lays out whatever spans the app publishes (`App.styled_texts`, see [styled-text.md](styled-text.md)). [examples/styled-edit](../examples/styled-edit/) is a complete, tested example.

## The events an app uses

| Need | Dagda supplies |
|---|---|
| Live selection for toolbar state (Off/On/Mixed) | `App.on_text_selection`: directional committed UTF-8 `anchor`/`caret`, separate from any preedit |
| What an edit replaces | `App.on_text_before_commit`: `range_start`, `range_end`, `inserted_text`, `source` (`Typing`, `IME_Commit`, `Return`, `Backspace`, `Paste`, ...) |
| The committed text | `text_edit.on_commit`, called once per accepted edit, after `on_text_before_commit` |
| Composition start and end | `App.on_composition`; on an IME commit, `on_commit` runs first and the composition ends after it |
| Undo/redo keys in the field | `text_edit.on_undo` (primary+Z) and `App.on_text_redo` (primary+Shift+Z; Ctrl+Y on Windows) |
| Formatting controls that keep the caret | `App.keep_text_focus_on_press` and `App.toggle_buttons` |
| Painting the spans | `App.styled_texts`, refreshed in the builder |

## One transaction per edit

1. In `on_text_before_commit`, keep the proposal's range and inserted text. Return the zero decision to accept it.
2. In `on_commit`, check that the new text equals `current[:range_start] + inserted + current[range_end:]`. Then apply that replacement to the text, the runs and the paragraphs together, and push one history entry.
3. Publish the new spans in the builder. The last observed selection can be one rebuild behind the text, for example after Backspace at the end or an undo to a shorter document. Clamp it to grapheme boundaries of the current text before using it for toolbar state or commands. App commands that pick their own ranges also clamp to grapheme boundaries. The model also resolves run boundaries against the committed text after each edit (see Merged clusters below).

A formatting command such as Bold is a style-only transaction. It changes spans, not text, so the host keeps the directional selection and any composition unchanged. Undo and redo restore text, spans and paragraph attributes as one snapshot. A style-only undo therefore keeps the selection too.

## Policy in the example (app-owned, not Dagda's)

- **Insertion at a run boundary** takes the style of the character before it. Typing after a bold word stays bold; typing just before it does not. At the start of a paragraph, the inserted text takes the style of the character after it.
- **A typing style** set by a formatting command on a collapsed caret applies to the next insertion at that caret. Moving the caret away clears it, even if the caret comes back. So does making a selection or leaving the field. A repaint, or a composition that starts at that caret, keeps it.
- **Merged clusters:** an edit can join characters into one grapheme, for example a combining accent typed after a letter. When that happens, the whole cluster takes the style of its first character, the base. Run boundaries are resolved against the committed text after every edit, so the app never reports a style inside a grapheme that the layout would ignore. Undo and redo restore the resolved snapshots.
- **A replacement across runs** takes the style of the first replaced character.
- **A paragraph split** (Return) gives the new paragraph the alignment of the paragraph it splits. **A join** (Backspace at a paragraph start) keeps the first paragraph's alignment.
- **An IME commit** follows the same insertion rule at the caret where composition started.

## Composition

- A rebuild that changes only spans or paragraph alignment, leaving the committed text and caret unchanged, keeps the composition and its preedit (`test_styled_edit_style_only_rebuild_keeps_composition`).
- Accepting 日本 produces one `IME_Commit` proposal and one commit, and only then the composition ends.
- Escape cancels a composition with no proposal and no commit.
- The preedit is painted by the #101 layout as a transient run with its own decoration. It does not take the app's typing style. The style applies when the text is committed.

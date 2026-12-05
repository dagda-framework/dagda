# Restore editing focus after a view swap

When a frame no longer contains the focused editable field, the host ends its text session. That is still the default. This example shows the opt-in that puts typing back when the field returns, for example after Present → Escape, or Hide → Show.

```sh
./scripts/odin.sh run examples/focus-restore -collection:dagda=.
```

Click in the headline, choose **Slide → Present**, press **Escape**, and type: the text lands where the caret was. The same happens with **Hide** and **Show**. Set `DAGDA_FOCUS_RESTORE=0` to see the old behavior, where typing does nothing until the field is clicked again.

## The API

Both calls run on the host thread: in `App.handle`, `App.on_key`, a menu command, or the view or canvas builder.

```odin
// Leaving the editing view: keep the host's saved focus with the app's own identity.
d.saved, d.has_saved = sdlhost.saved_text_focus()
d.saved_slide = d.slide

// Returning to it: restore only if the app's selection still names that object.
if d.has_saved && d.saved_slide == d.slide {
	_ = sdlhost.restore_text_focus(d.saved.id)
}
return true // rebuild; the restore is applied on this rebuild
```

- `saved_text_focus() -> (Text_Focus, bool)` returns the focused field's ID with its directional selection (`anchor`, `caret`, UTF-8 byte offsets). With no field focused, it returns the last field whose session ended (it left the frame, or a click landed elsewhere) as long as no other field or button has taken keyboard focus since.
- `restore_text_focus(id) -> bool` is accepted only inside `App.handle` (button, menu, keyboard or driver activation), `App.on_key`, or the builder. Anywhere else it returns false. It returns false, and queues nothing, unless the saved session is for exactly `id` and no field is focused. The request belongs to the callback that made it. If that callback returns true, the rebuild it causes applies the request before any later queued input, so a key typed straight after Escape reaches the field. If the callback returns false, the request is dropped as it returns, and no later, unrelated rebuild can apply it.

On that rebuild the host restores focus only if `id` is again an eligible editable target in the frame and nothing has taken keyboard focus in the meantime. The anchor and caret are clamped to grapheme boundaries of the field's current text, so a reversed selection keeps its direction and text that changed while the field was away is handled safely. A composition that was active when the field left is cancelled as before and is not reopened.

The host never restores on its own. Element IDs are app-owned, and an ID can come back naming a different object, such as the headline slot on another slide or in another document. The app decides. This example restores only if the selected slide is the one that was being edited. If you move to another slide while presenting and press Escape, nothing is restored.

## Acceptance

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/focus-restore/tests/e2e_focus_restore.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/focus-restore/tests/e2e_focus_restore.py
```

The test enters Present through the menu bar. It sends Escape and `X` in one input batch with no click in between, then checks for `abXcd` and exactly one writer commit. It also covers the reversed-selection round trip, Hide and Show, moving to another slide during Present, a Tab focus change in between, and the opt-out.

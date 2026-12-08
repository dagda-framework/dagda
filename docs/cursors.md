# Pointer shapes and tool cursors (#282)

`App.pointer_shape` is the single place that decides the pointer for the
current hover. Returning `.Auto` keeps today's behaviour (text I-beam
over an editable field, the default elsewhere). Menus, popups and the
menu bar keep the host default regardless, because the host reports
them as no-target before the callback's shape is used.

Beyond the editing and resizing shapes, an app can return the system
tool shapes SDL provides:

| `Pointer_Shape` | Driver spelling | SDL system cursor |
|---|---|---|
| `.Hand` | `hand` | `SDL_SYSTEM_CURSOR_POINTER` (pointing hand) |
| `.Crosshair` | `crosshair` | `SDL_SYSTEM_CURSOR_CROSSHAIR` |
| `.Wait` | `wait` | `SDL_SYSTEM_CURSOR_WAIT` |
| `.Progress` | `progress` | `SDL_SYSTEM_CURSOR_PROGRESS` |
| `.Not_Allowed` | `not-allowed` | `SDL_SYSTEM_CURSOR_NOT_ALLOWED` |
| `.Copy` | `copy` | none — falls back to the platform default |

The value is per window: each `sdlhost.run` window tracks its own
current shape, creates each system cursor at most once per shape, and
releases them all at exit (restoring any saved cursor first).

## Reading the current shape (drivers)

```json
{"op":"cursor"}  ->  {"ok":true,"shape":"crosshair"}
```

The reply is the shape last selected for that window (`auto` before
any hover resolves one). A tool-mode app can therefore be checked
end-to-end through the driver: arm the tool, move over the canvas,
read the shape. See `examples/tool-cursors`, whose test walks a toolbar
(Hand) → armed canvas (Crosshair) → brush (Hand) → notes field (Text)
→ open menu (Default) on the dummy and offscreen drivers.

## Custom image cursors

Not in this batch. SDL exposes no *system* copy cursor either, which
is why `.Copy` degrades to the default cursor while the driver still
reports `copy`; an app needing a true custom glyph (an RGBA image
cursor with a hotspot) is future work — the pointer-shape callback
remains where it will plug in.

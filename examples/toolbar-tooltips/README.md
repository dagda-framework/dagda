# Toolbar tooltips

Tooltips on toolbar hover and keyboard focus (issue #104). See [docs/tooltips.md](../../docs/tooltips.md) for the contract.

```sh
./scripts/odin.sh run examples/toolbar-tooltips -collection:dagda=.
```

- **Hover:** rest the pointer on **B**, the text-less Italic button, or **U** to see each tooltip, with the chord its Format menu command is bound to.
- **Keyboard:** Tab to a control to see its tooltip without the pointer.
- **Rebind:** removes or restores the Bold binding, and the chord in the Bold tooltip follows.
- **Edge:** the **?** button sits in the bottom-right corner, so its tooltip opens above it.

Toolbar presses keep text focus. Typing, the selection and an IME composition in the field are unaffected by tooltips.

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/toolbar-tooltips/tests/e2e_toolbar_tooltips.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/toolbar-tooltips/tests/e2e_toolbar_tooltips.py
```

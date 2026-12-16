# Smooth 1x text specimen

Renders dark-mode and light-mode 12–15 px UI text side by side, including
`"No messages"`, `"Workspace"`, and `"Find"`.

```sh
./scripts/odin.sh build examples/smooth-text -collection:dagda=. -out:build/smooth-text
build/smooth-text --snap build/smooth-after.png --tree build/smooth-after.json
build/smooth-text --legacy --snap build/smooth-before.png --tree build/smooth-before.json
```

Pass `--legacy` (or set `DAGDA_LEGACY_TEXT=1`) to opt out to v0.18.0 full-hinted
rendering. Run the acceptance test:

```sh
python3 examples/smooth-text/tests/e2e_smooth_text.py
```

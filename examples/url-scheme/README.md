# URL Scheme and Single-Instance Example

Demonstrates custom URL scheme handling (`dagda-demo://…`) and per-user
single-instance locking in Dagda ([#350](https://github.com/dagda-framework/dagda/issues/350)).

## Build and try it

```sh
./scripts/odin.sh build examples/url-scheme -collection:dagda=. -out:build/url-scheme
./scripts/odin.sh build examples/dagda-client -collection:dagda=. -out:build/dagda-client

# Start the first instance with a launch URL
./build/url-scheme --socket /tmp/url-demo.sock dagda-demo://welcome &
APP=$!

# Launch a second instance with another URL: it forwards the URL and exits 0
./build/url-scheme dagda-demo://item/42

# Or simulate an open-URL event through the driver socket
./build/dagda-client /tmp/url-demo.sock open-url dagda-demo://from-driver
./build/dagda-client /tmp/url-demo.sock inspect url.last

kill "$APP"
```

## Packaging

`package.json` declares `"url_schemes": [{"scheme": "dagda-demo", "name": "Dagda URL Demo link"}]`,
which `scripts/dagda-package.py` registers in:

- macOS `Info.plist` (`CFBundleURLTypes`)
- Linux `.desktop` and AppImage (`MimeType=x-scheme-handler/dagda-demo;` and `Exec=… %u`)
- the Windows Dagda installer (`HKCU\Software\Classes\dagda-demo` with `URL Protocol` and `"%1"`; see [docs/installer.md](../../docs/installer.md))

## Test

```sh
SDL_VIDEODRIVER=dummy python3 examples/url-scheme/tests/e2e_url_scheme.py
```

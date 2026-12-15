# Updates

An app that checks for, downloads and installs signed updates with
`dagda:dagda/update` (#353). It shows its version, a status line, and
Check, Download and "Restart to update" buttons; the updater does the rest.
See [docs/updates.md](../../docs/updates.md).

```sh
./scripts/odin.sh build examples/updates -collection:dagda=. -out:build/updates
./build/updates --snap build/updates.png --tree build/updates.json
```

Built like this it has no public key, so its status line says updates are
not configured. The end-to-end test makes a key, builds 1.0.0 and 1.1.0
with it (`-define:DAGDA_UPDATE_PUBLIC_KEY=…`), serves a signed release from
127.0.0.1, and updates an installed copy in a temporary folder (macOS and
Linux):

```sh
./scripts/odin.sh build examples/dagda-client -collection:dagda=. -out:build/dagda-client
python3 examples/updates/tests/updates_e2e_test.py --client build/dagda-client
```

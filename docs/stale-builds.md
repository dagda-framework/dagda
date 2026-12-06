# Stale builds

An agent (or a person) edits an app's source, forgets to rebuild, and drives
the old executable. Every check then passes or fails for the wrong reason.
The `dagda` CLI refuses to drive a development build whose sources changed
after it was built, and prints the exact command that rebuilds it.

## Development builds

A development build records which sources it was built from. `dagda dev`
builds every app this way, and so does the rebuild command the CLI prints:

```sh
odin build PKG_DIR -collection:dagda=DAGDA -out:EXE \
  -define:DAGDA_SOURCE_FINGERPRINT=fnv1a64:... \
  -define:DAGDA_SOURCE_DIR=/abs/PKG_DIR \
  -define:DAGDA_BUILD_ROOT=/abs/DAGDA
```

- **Fingerprint:** a hash of the app's own Odin sources, made by
  `devloop.source_fingerprint` in `tools/devloop`. It covers the package
  directory and the app-owned packages nested under it. It hashes content
  only, so touching a file without changing it changes nothing.
- **What the app reports:** `sdlhost.build_info()` returns the three values.
  The driver's `about` reply carries them as
  `"build":{"fingerprint","source_dir","dagda_root"}`.
- **Ordinary builds:** a build without these defines reports no `build` and
  is never checked. That includes every build from before v0.6.0.

## The check

Every CLI command that connects to an app runs the check: `inspect`,
`capture`, `invoke`, `edit`, `input` and `wait`. `list`, `doctor` and
`version` don't. Discovery has already asked the app who it is (the
read-only `about` request, which is where `build` comes from); the check
runs after that and before the requested command is sent. The CLI
fingerprints `source_dir` again and compares the result with the build's.
If they differ, or the sources can't be fully fingerprinted (unreadable, or
nested deeper than the source scan goes), the command fails without sending
the requested command:

```json
{"ok":false,"command":"invoke","app":{...,"build":{...}},
 "error":{"code":"Stale_Build","phase":"connect","may_have_applied":false,
          "message":"counter was built from older sources than /work/counter",
          "build_fingerprint":"fnv1a64:...","source_fingerprint":"fnv1a64:...",
          "source_dir":"/work/counter",
          "rebuild":"/dagda/.tools/odin-.../odin build /work/counter ...",
          "rebuild_argv":["/dagda/.tools/odin-.../odin","build","/work/counter","..."],
          "hint":"run the rebuild command (stop the app first where ...) ..."}}
```

- **Exit code:** 1.
- **Human output:** prints the message, then the rebuild command on its own
  line.
- **`rebuild`:** quoted for the local shell (POSIX `sh`, or `cmd.exe` on
  Windows), so it can be pasted as printed, even for paths that contain
  spaces, quotes or `$`.
- **`rebuild_argv`:** the same command as an argument list, for programs.
- **When there is no rebuild command:** `rebuild` and `rebuild_argv` are
  given only when the source scan succeeded and the build's Dagda checkout
  and pinned compiler were found. Otherwise the error leaves them out:
  `source_fingerprint` is `""` when the scan was incomplete, and `hint` says
  what to rebuild from where, or that `--allow-stale` drives the build
  anyway.

The rebuild command rebuilds the same executable from the current sources,
with the Dagda checkout and pinned compiler the app was built with. To use
it:

1. Stop the app. Windows can't replace a running executable.
2. Run the command.
3. Start the app again. It is now fresh.

## Driving an old build on purpose

`--allow-stale` skips the refusal. The command runs as usual:

- `--json` success results carry
  `"stale":{"build_fingerprint","source_fingerprint","source_dir"}`.
- Human output prints a warning on stderr.

## Tests

`tests/stale-build/stale_build_test.py` runs the real CLI against a real
counter, under a temporary path with spaces, an apostrophe and `$`. The
counter has a nested helper package. The test covers:

- refusal, and the printed rebuild command run through the shell;
- `--allow-stale`;
- that only content changes count, not timestamps;
- an edit to the nested package alone;
- a restart after rebuilding;
- an ordinary build, which is never checked.

```sh
SDL_VIDEODRIVER=dummy python3 tests/stale-build/stale_build_test.py
```

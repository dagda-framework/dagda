# Source locations in inspect (#168)

`inspect` can report where each element was declared:
`"source":{"file":"...","line":N,"column":N}` (1-based line/column).
Elements without a recorded site omit `source`; existing consumers are
unchanged. This shape is the schema other tools consume (e.g. `dagda
verify`, #165: dagda `Source_Location{file,line,column}`, per-ID
`Source_Location_Entry{id,source}`).

## Opt in (development only)

Public element literals do not change. Declare elements through
`dagda.declare_element` / `dagda.declare_canvas_element`, or wrap an
existing literal with `dagda.annotate_element` /
`dagda.annotate_canvas_element` (as the counter does), which return the
usual literal plus a source entry captured on that line, keep the entries in
an app-owned array, and lend it to the host:

```odin
DEV_SOURCES :: #config(DAGDA_SOURCE_LOCATIONS, false) // as in examples/counter
// In the host-thread builder, one declaration per line; the entries array
// and the App assignment are dev-only (guarded so the same code compiles
// with the define off, where the table type is zero-sized):
el0, src0 := dagda.annotate_canvas_element({info = {id = 1, role = "counter.value"}, kind = .Label, text = text, bounds = {}})
c.elements[0] = el0
when DEV_SOURCES { c.sources[0] = src0 }
// in main, after building app := sdlhost.App{...}:
when DEV_SOURCES { app.source_locations = counter.sources[:] }
```

Core-only consumers use `dagda.resolve_with_source_locations` /
`resolve_canvas_with_source_locations`. Recording happens only in builds
with `-define:DAGDA_SOURCE_LOCATIONS=true`:

```sh
./scripts/odin.sh build examples/counter -collection:dagda=. -out:build/counter -define:DAGDA_SOURCE_LOCATIONS=true
./build/counter --socket /tmp/app.sock &  # then: dagda-client /tmp/app.sock inspect
# counter.value     -> "source":{"file":".../examples/counter/main.odin","line":32,"column":15}
# counter.increment -> "source":{"file":".../examples/counter/main.odin","line":35,"column":15}
```

## Release cost

Without the define the declare helpers return zero entries and inspect
omits `source`. Storage is compile-gated: the source table member on
`Frame` and `sdlhost.App` is a zero-sized type in release builds, so
`Element`, `Canvas_Element`, `Resolved_Element`, `Frame` and `App` are
all byte-identical to before (48/64/112/360/1112 bytes), the declare
signatures carry no `#caller_location` (no source path is materialised
in the binary), and lookups, host attachment and menu projection are
compiled out. No allocation or per-frame work is added.
`file` is the path as the compiler saw it, so it may be absolute on the
build machine — development metadata, never shipped semantics.

The in-window inspector ([inspector.md](inspector.md), #184) shows the same
`file:line:column` for the element you pick, in builds with both
`-define:DAGDA_SOURCE_LOCATIONS=true` and `-define:DAGDA_INSPECTOR=true`.

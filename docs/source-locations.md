# Source locations in inspect (#168)

`inspect` can report where each element was declared:
`"source":{"file":"...","line":N,"column":N}` (1-based line/column).
Elements without a recorded site omit `source`; existing consumers are
unchanged. This shape is the schema other tools consume (e.g. `dagda
verify`, #165: dagda `Source_Location{file,line,column}`, per-ID
`Source_Location_Entry{id,source}`).

## Opt in (development only)

Public element literals do not change. Declare elements through
`dagda.declare_element` / `dagda.declare_canvas_element`, which return the
usual literal plus a source entry captured on that line, keep the entries in
an app-owned array, and lend it to the host:

```odin
c.elements[0], c.sources[0] = dagda.declare_canvas_element({id = 1, role = "counter.value"}, .Label, text, {})
// in main:  source_locations = counter.sources[:],   // sdlhost.App field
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
omits `source`. `Element`, `Canvas_Element` and `Resolved_Element` are
byte-identical to before (48/64/112 bytes); the only layout change is one
borrowed slice header on `Frame`. No allocation or per-frame work is added.
`file` is the path as the compiler saw it, so it may be absolute on the
build machine — development metadata, never shipped semantics.

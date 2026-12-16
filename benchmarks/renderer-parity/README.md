# Renderer parity throughput benchmark (#319, #329)

Measures full-frame `1200x800` repaints (`damage_init(&h.damage, true)`) with
400 shapes of `50x30` in five modes:

- **Mode 0:** 400 sharp opaque rectangles (`corner_radius = 0`)
- **Mode 1:** 400 rounded opaque rectangles (`corner_radius = 6`)
- **Mode 2:** 400 rounded rectangles (`r = 6`) + translucent rounded overlay (`1160x760`, `a = 128`, `r = 16`)
- **Mode 3:** 400 rounded rectangles (`r = 6`) + translucent sharp scrim (`1160x760`, `a = 128`, `r = 0`)
- **Mode 4:** 400 rounded rectangles (`r = 6`), each immediately followed by a 2px line drawn across its rounded edge (overlap scene)

The benchmark enforces frame-time regression ceilings on Metal and OpenGL so
snapping and contour rendering never introduce per-shape GPU stalls or
readbacks.

## Reproduce

```sh
# macOS (Metal)
python3 benchmarks/renderer-parity/run.py

# Linux (OpenGL offscreen)
python3 benchmarks/renderer-parity/run.py

# Software reference
python3 benchmarks/renderer-parity/run.py --software
```

The runner compiles `dagda/sdlhost/renderer_parity_bench_test.odin` with
`-o:speed -define:DAGDA_RENDERER_BENCH=true -define:ODIN_TEST_INLINE=true`.
Pass `--opt=minimal` to match default unoptimized `odin test` builds.

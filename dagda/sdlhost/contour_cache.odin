package sdlhost

// Kept contour fills.
//
// paint_contour_rows works out, row by row, the coverage of every pixel of a
// rounded rectangle or ellipse, at CONTOUR_SUBROWS samples per edge row. That
// costs far more than the fills it ends in, and a frame usually draws the same
// few shapes many times: every row of a list has the same card, button and
// badge, and a scroll by whole pixels moves them without changing them.
//
// The coverage is worked out relative to the shape's top-left device pixel,
// so the fills depend only on the shape's size, its offset within that pixel,
// its radii, band, colours and corner style. The first draw records them for
// the whole shape; later draws with the same key replay them, cut to the rows
// and columns that draw may paint. The calls carry the same rectangles and
// colours as a fresh computation, so the pixels are the same on every
// renderer.

import "base:runtime"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// A shape with more fills than this is drawn without being kept.
CONTOUR_CACHE_MAX_FILLS :: 16_384
// The cache starts again when it would hold more than this many shapes, or
// more fills than CONTOUR_CACHE_BUDGET (about 4 MB).
CONTOUR_CACHE_MAX_SHAPES :: 2048
CONTOUR_CACHE_BUDGET :: 262_144

Contour_Fill :: struct {
	x0, y0, x1, y1: i32,
	color:          dagda.Color,
}

Contour_Key :: struct {
	fx, fy, w, h, rx, ry, dx, dy: f32,
	fill, stroke:                 dagda.Color,
	style:                        dagda.Corner_Style,
}

// Contour_Sink takes the fills of one contour, in coordinates relative to
// origin: it paints them (renderer set) or records them.
Contour_Sink :: struct {
	renderer: ^sdl.Renderer,
	origin:   [2]int,
	record:   ^[dynamic]Contour_Fill,
}

Contour_Cache :: struct {
	shapes: map[Contour_Key][]Contour_Fill,
	fills:  int,
	// Counters for tests and profiling.
	hits:   int,
	misses: int,
}

@(private = "package", thread_local)
contour_cache: Contour_Cache

// contour_cache_disabled turns the cache off on this thread: every contour is
// worked out afresh. Tests set it to compare the two paths.
@(private = "package", thread_local)
contour_cache_disabled: bool

contour_sink_fill :: proc(sink: ^Contour_Sink, x0, y0, x1, y1: int, color: dagda.Color) {
	if sink.record != nil {
		append(sink.record, Contour_Fill{i32(x0), i32(y0), i32(x1), i32(y1), color})
		return
	}
	sdl.SetRenderDrawColor(sink.renderer, color.r, color.g, color.b, color.a)
	rect := sdl.FRect{f32(x0 + sink.origin.x), f32(y0 + sink.origin.y), f32(x1 - x0), f32(y1 - y0)}
	sdl.RenderFillRect(sink.renderer, &rect)
}

contour_cache_clear :: proc() {
	for _, fills in contour_cache.shapes { delete(fills, runtime.heap_allocator()) }
	clear(&contour_cache.shapes)
	contour_cache.fills = 0
}

contour_cache_destroy :: proc() {
	contour_cache_clear()
	delete(contour_cache.shapes)
	contour_cache = {}
}

// contour_cache_paint paints the contour b (relative to origin) from kept
// fills, cut to rows (also relative to origin), recording them first if this
// shape has not been drawn before. It returns false when the shape is not
// kept, and the caller works it out itself.
contour_cache_paint :: proc(r: ^sdl.Renderer, b: sdl.FRect, rx, ry, dx, dy: f32, fill, stroke: dagda.Color, rows: sdl.Rect, origin: [2]int, style: dagda.Corner_Style) -> bool {
	if contour_cache_disabled { return false }
	for v in ([8]f32{b.x, b.y, b.w, b.h, rx, ry, dx, dy}) {
		if math.is_nan(v) || math.is_inf(v) { return false }
	}
	// + 0 folds -0 into 0, so keys that compare equal also hash equal.
	key := Contour_Key{b.x + 0, b.y + 0, b.w + 0, b.h + 0, rx + 0, ry + 0, dx + 0, dy + 0, fill, stroke, style}
	fills, found := contour_cache.shapes[key]
	if found {
		contour_cache.hits += 1
	} else {
		contour_cache.misses += 1
		// The cache outlives any one frame, host or test, so it takes its
		// memory from the heap rather than the caller's allocator.
		alloc := runtime.heap_allocator()
		if contour_cache.shapes == nil { contour_cache.shapes = make(map[Contour_Key][]Contour_Fill, 64, alloc) }
		recorded := make([dynamic]Contour_Fill, 0, 64, alloc)
		sink := Contour_Sink{record = &recorded}
		contour_rows_emit(&sink, b, rx, ry, dx, dy, fill, stroke, canvas_outer_rect(b), style)
		if len(recorded) > CONTOUR_CACHE_MAX_FILLS {
			delete(recorded)
			return false
		}
		if len(contour_cache.shapes) >= CONTOUR_CACHE_MAX_SHAPES || contour_cache.fills + len(recorded) > CONTOUR_CACHE_BUDGET {
			contour_cache_clear()
		}
		shrink(&recorded)
		fills = recorded[:]
		contour_cache.shapes[key] = fills
		contour_cache.fills += len(fills)
	}
	cx0, cy0 := i32(rows.x), i32(rows.y)
	cx1, cy1 := cx0 + i32(max(rows.w, 0)), cy0 + i32(max(rows.h, 0))
	last: dagda.Color
	have_color := false
	for f in fills {
		x0, y0 := max(f.x0, cx0), max(f.y0, cy0)
		x1, y1 := min(f.x1, cx1), min(f.y1, cy1)
		if x1 <= x0 || y1 <= y0 { continue }
		if !have_color || f.color != last {
			sdl.SetRenderDrawColor(r, f.color.r, f.color.g, f.color.b, f.color.a)
			last, have_color = f.color, true
		}
		rect := sdl.FRect{f32(int(x0) + origin.x), f32(int(y0) + origin.y), f32(x1 - x0), f32(y1 - y0)}
		sdl.RenderFillRect(r, &rect)
	}
	return true
}

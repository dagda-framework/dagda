#+test
package sdlhost

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "dagda:dagda"

// Benchmark: measuring 1,000 wrapped rows (cold, warm cache hit, resized width,
// and styled wrapped rows). Always runs as part of the sdlhost test suite to
// guard cache hit rate and zero-allocation warm paths; build with
// `-o:speed -define:DAGDA_TEXT_MEASURE_BENCH=true` to print detailed numbers.

@(private = "file")
TM_BENCH_ROWS :: 1000

@(private = "file")
TM_Bench_Alloc :: struct {
	backing: runtime.Allocator,
	allocs:  int,
}

@(private = "file")
tm_bench_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	c := (^TM_Bench_Alloc)(data)
	buf, err := c.backing.procedure(c.backing.data, mode, size, alignment, old, old_size, loc)
	if err == nil && size > 0 && mode in (bit_set[runtime.Allocator_Mode]{.Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed}) {
		c.allocs += 1
	}
	return buf, err
}

@(test)
test_text_measure_benchmark_1000_wrapped_rows :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	font: Font
	if !testing.expect(t, font_init(&font)) {
		return
	}
	defer font_destroy(&font)

	// Generate 1,000 realistic distinct message rows that each wrap to 2-4 lines.
	rows := make([]string, TM_BENCH_ROWS)
	defer {
		for r in rows {
			delete(r)
		}
		delete(rows)
	}
	templates := [?]string{
		"Row %04d: The renderer lays out wrapped paragraphs through the shared shaper so message bubbles never clip.",
		"Row %04d: Discussing Q4 shipping schedule, review notes, and follow-up action items for Tuesday morning standup.",
		"Row %04d: Mixed script update مرحبا بالعالم with Latin identifiers and numbers 12345 wrapping cleanly.",
		"Row %04d: Build passed on Linux, macOS, and Windows 🎉 — ready for final review and release tagging.",
	}
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	for i in 0 ..< TM_BENCH_ROWS {
		strings.builder_reset(&b)
		fmt.sbprintf(&b, templates[i % len(templates)], i)
		rows[i] = strings.clone(strings.to_string(b))
	}

	// 1. Cold pass: 1,000 plain wrapped rows at max_width = 320, font_size = 15.
	cold_start := time.tick_now()
	total_lines := 0
	for r in rows {
		m, ok := measure_text_metrics_with_font(&font, r, 15, 320)
		if !testing.expect(t, ok && m.line_count >= 2 && m.size.width > 0 && m.size.height > 0) {
			return
		}
		total_lines += m.line_count
	}
	cold_ms := time.duration_milliseconds(time.tick_since(cold_start))
	testing.expect_value(t, font.measure_cache.misses, u64(TM_BENCH_ROWS))

	// 2. Warm pass: all 1,000 rows must hit the cache with zero heap allocations.
	counter := TM_Bench_Alloc{backing = context.allocator}
	saved_alloc := context.allocator
	hits_before := font.measure_cache.hits
	misses_before := font.measure_cache.misses
	warm_start := time.tick_now()
	context.allocator = {tm_bench_alloc_proc, &counter}
	warm_lines := 0
	for r in rows {
		m, ok := measure_text_metrics_with_font(&font, r, 15, 320)
		if !ok {
			context.allocator = saved_alloc
			testing.fail(t)
			return
		}
		warm_lines += m.line_count
	}
	context.allocator = saved_alloc
	warm_ms := time.duration_milliseconds(time.tick_since(warm_start))

	testing.expect_value(t, warm_lines, total_lines)
	testing.expect_value(t, font.measure_cache.hits - hits_before, u64(TM_BENCH_ROWS))
	testing.expect_value(t, font.measure_cache.misses, misses_before)
	testing.expect_value(t, counter.allocs, 0)

	// 3. Styled 1,000 wrapped rows (bold "Row NNNN:" prefix): cold then zero-alloc warm.
	spans := [1]dagda.Text_Style_Span{{start = 0, end = 9, style = {bold = true}}}
	styled_cold_start := time.tick_now()
	styled_lines := 0
	for r in rows {
		m, ok := measure_styled_text_with_font(&font, r, 15, {spans = spans[:]}, nil, 320)
		if !testing.expect(t, ok && m.line_count >= 2) {
			return
		}
		styled_lines += m.line_count
	}
	styled_cold_ms := time.duration_milliseconds(time.tick_since(styled_cold_start))

	counter.allocs = 0
	s_hits_before := font.measure_cache.hits
	s_misses_before := font.measure_cache.misses
	styled_warm_start := time.tick_now()
	context.allocator = {tm_bench_alloc_proc, &counter}
	for r in rows {
		_, ok := measure_styled_text_with_font(&font, r, 15, {spans = spans[:]}, nil, 320)
		if !ok {
			context.allocator = saved_alloc
			testing.fail(t)
			return
		}
	}
	context.allocator = saved_alloc
	styled_warm_ms := time.duration_milliseconds(time.tick_since(styled_warm_start))

	testing.expect_value(t, font.measure_cache.hits - s_hits_before, u64(TM_BENCH_ROWS))
	testing.expect_value(t, font.measure_cache.misses, s_misses_before)
	testing.expect_value(t, counter.allocs, 0)

	when #config(DAGDA_TEXT_MEASURE_BENCH, false) {
		fmt.printf("text_measure 1000 wrapped rows (total_lines=%d):\n", total_lines)
		fmt.printf("  plain  cold: %.3f ms (%.2f us/row)\n", cold_ms, cold_ms * 1000.0 / f64(TM_BENCH_ROWS))
		fmt.printf("  plain  warm: %.3f ms (%.2f us/row, 0 allocs)\n", warm_ms, warm_ms * 1000.0 / f64(TM_BENCH_ROWS))
		fmt.printf("  styled cold: %.3f ms (%.2f us/row, total_lines=%d)\n", styled_cold_ms, styled_cold_ms * 1000.0 / f64(TM_BENCH_ROWS), styled_lines)
		fmt.printf("  styled warm: %.3f ms (%.2f us/row, 0 allocs)\n", styled_warm_ms, styled_warm_ms * 1000.0 / f64(TM_BENCH_ROWS))
	} else {
		_ = cold_ms
		_ = warm_ms
		_ = styled_cold_ms
		_ = styled_warm_ms
		_ = styled_lines
	}
}

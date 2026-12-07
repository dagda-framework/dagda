#+test
#+private
package sdlhost

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "dagda:dagda"
import sdl "vendor:sdl3"

when #config(DAGDA_PARAGRAPH_BENCH, false) {
	@(thread_local)
	paragraph_bench_measurements: int

	Bench_Counts :: struct {
		backing: runtime.Allocator,
		allocations, requested_bytes: int,
	}

	bench_alloc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
		c := (^Bench_Counts)(data)
		buf, err := c.backing.procedure(c.backing.data, mode, size, alignment, old, old_size, loc)
		if err == nil && size > 0 && mode in (bit_set[runtime.Allocator_Mode]{.Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed}) {
			c.allocations += 1
			c.requested_bytes += size
		}
		return buf, err
	}

	BENCH_COUNT :: 128
	BENCH_MIDDLE :: BENCH_COUNT / 2
	Bench_Deck :: struct {
		text: string,
		spans: [BENCH_COUNT]dagda.Text_Style_Span,
		entries: [1]dagda.Styled_Text_Entry,
		elements: [1]dagda.Canvas_Element,
	}

	bench_canvas :: proc(data: rawptr) -> dagda.Canvas {
		deck := (^Bench_Deck)(data)
		deck.elements[0] = {info = {id = 1, role = "body"}, kind = .Label, text = deck.text, bounds = {8, 8, 624, 344}}
		deck.entries[0] = {id = 1, spans = deck.spans[:]}
		return {size = {640, 360}, elements = deck.elements[:]}
	}

	bench_commit :: proc(data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
		deck := (^Bench_Deck)(data)
		delta := len(new_text) - len(deck.text)
		text := strings.clone(new_text)
		delete(deck.text)
		deck.text = text
		for i in BENCH_MIDDLE + 1 ..< BENCH_COUNT {
			deck.spans[i].start += delta
			deck.spans[i].end += delta
		}
		return true
	}

	@(test)
	paragraph_input_to_frame :: proc(t: ^testing.T) {
		counts := Bench_Counts{backing = context.allocator}
		context.allocator = {bench_alloc, &counts}
		deck: Bench_Deck
		builder: strings.Builder
		for i in 0 ..< BENCH_COUNT {
			if i > 0 { strings.write_byte(&builder, '\n') }
			start := strings.builder_len(builder)
			fmt.sbprintf(&builder, "Slide %03d: Quarterly sales grew by 20%% in Japan and Korea.", i)
			deck.spans[i] = {start = start, end = start + 9, style = {bold = true, font_size = 18}}
		}
		deck.text = strings.clone(strings.to_string(builder))
		strings.builder_destroy(&builder)
		defer delete(deck.text)
		ids := [?]dagda.Object_Id{1}
		h := Host{app = {
			title = "Paragraph benchmark", width = 640, height = 360,
			user_data = &deck, canvas = bench_canvas, styled_texts = deck.entries[:],
			text_edit = {enabled = true, on_commit = bench_commit},
			editable_text_targets = ids[:], multiline_text_targets = ids[:],
		}}
		h.menu.highlighted = -1
		if !testing.expect(t, sdl.Init({.VIDEO})) { return }
		defer sdl.Quit()
		if !testing.expect(t, sdl.CreateWindowAndRenderer("Paragraph benchmark", 640, 360, {.HIDDEN}, &h.window, &h.renderer)) { return }
		defer sdl.DestroyWindow(h.window)
		defer sdl.DestroyRenderer(h.renderer)
		h.ime_window = h.window
		if !testing.expect(t, font_init(&h.font)) { return }
		when !#config(DAGDA_PARAGRAPH_BASELINE, false) {
			if _, fresh := os.lookup_env("DAGDA_BENCH_FRESH", context.temp_allocator); fresh {
				h.font.paragraph_cache.disabled = true
			}
		}
		defer {
			font_destroy(&h.font)
			text_edit_destroy(&h.text_edit)
			dagda.frame_destroy(&h.frame)
			dagda.frame_destroy(&h.driver_frame)
			delete(h.styled_texts)
			delete(h.styled_text_spans)
			delete(h.styled_text_aligns)
		}
		cold := counts
		cold_start := time.tick_now()
		paragraph_bench_measurements = 0
		if !testing.expect(t, host_rebuild_frame(&h) && text_edit_focus_id(&h.text_edit, h.window, &h.font, h.frame, h.app.text_edit, 1, ids[:], ids[:])) { return }
		start_caret := deck.spans[BENCH_MIDDLE].end + 5
		dagda.set_caret(&h.text_edit.session, deck.text, start_caret, false)
		if !testing.expect(t, host_render(&h)) { return }
		cold_us := time.duration_microseconds(time.tick_since(cold_start))
		cold_calls := counts.allocations - cold.allocations
		cold_bytes := counts.requested_bytes - cold.requested_bytes
		fmt.println("sample,operation,paragraphs_measured,allocation_calls,requested_bytes,input_to_present_us")
		fmt.printf("0,initial,%d,%d,%d,%.3f\n", paragraph_bench_measurements, cold_calls, cold_bytes, cold_us)
		for sample in 0 ..< 15 {
			for op in ([?]string{"typing", "color", "size", "caret"}) {
				ev: sdl.Event
				ev.type = .TEXT_INPUT
				ev.text.text = "x"
				before_caret := h.text_edit.session.caret
				before_count := counts
				paragraph_bench_measurements = 0
				start := time.tick_now()
				ok := false
				switch op {
				case "typing":
					ok = host_dispatch_text_event(&h, &ev)
				case "color":
					deck.spans[BENCH_MIDDLE].style.color = sample % 2 == 0 ? dagda.Color{240, 80, 100, 255} : dagda.Color{80, 200, 250, 255}
					ok = host_rebuild_frame(&h)
				case "size":
					deck.spans[BENCH_MIDDLE].style.font_size = sample % 2 == 0 ? 22 : 18
					ok = host_rebuild_frame(&h)
				case "caret":
					ev.type = .KEY_DOWN
					ev.key.key = sdl.K_LEFT
					rebuild, pending, _ := host_dispatch_key_event(&h, &ev)
					ok = !rebuild && !pending
				}
				ok = ok && host_sync_text_selection(&h) && host_present(&h)
				us := time.duration_microseconds(time.tick_since(start))
				calls := counts.allocations - before_count.allocations
				bytes := counts.requested_bytes - before_count.requested_bytes
				if !testing.expect(t, ok) { return }
				if op == "typing" && !testing.expect_value(t, h.text_edit.session.caret, before_caret + 1) { return }
				if op == "caret" && !testing.expect_value(t, h.text_edit.session.caret, before_caret - 1) { return }
				if sample >= 3 {
					fmt.printf("%d,%s,%d,%d,%d,%.3f\n", sample - 2, op, paragraph_bench_measurements, calls, bytes, us)
				}
			}
		}
	}
}

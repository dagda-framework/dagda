#+test
package dagda

import "core:math"
import "core:testing"

@(test)
test_strikethrough_style_is_set_and_not_background_only :: proc(t: ^testing.T) {
	s := Text_Style{strikethrough = true}
	testing.expect(t, text_style_is_set(s))
	testing.expect(t, !text_style_only_background(s))

	bg_and_strike := Text_Style{background = Color{255, 255, 0, 255}, strikethrough = true}
	testing.expect(t, !text_style_only_background(bg_and_strike))

	span := Text_Style_Span{start = 0, end = 5, style = s}
	testing.expect(t, text_style_span_valid("hello world", span))
}

@(test)
test_text_link_and_inline_image_validation :: proc(t: ^testing.T) {
	// "Cafe\u0301 @alice \uFFFC"
	//  012345 6 7..13 14 15..18
	text := "Cafe\u0301 @alice \uFFFC"
	testing.expect(t, text_link_valid(text, {id = 1, start = 0, end = 6, action_id = 10}))
	// Splitting decomposed grapheme e + U+0301 is rejected.
	testing.expect(t, !text_link_valid(text, {id = 1, start = 0, end = 4, action_id = 10}))
	testing.expect(t, !text_link_valid(text, {id = 1, start = 4, end = 6, action_id = 10}))
	// Empty / reversed / out-of-range rejected.
	testing.expect(t, !text_link_valid(text, {id = 1, start = 6, end = 6, action_id = 10}))
	testing.expect(t, !text_link_valid(text, {id = 1, start = 7, end = 5, action_id = 10}))
	testing.expect(t, !text_link_valid(text, {id = 1, start = 0, end = len(text) + 1, action_id = 10}))
	// Entity kind valid.
	testing.expect(t, text_link_valid(text, {id = 1, start = 7, end = 13, action_id = 11, kind = .Entity}))

	// Inline image over U+FFFC (3 bytes).
	img_start := len(text) - 3
	testing.expect(t, inline_image_valid(text, {id = 1, start = img_start, end = len(text), image_id = 99}))
	// Splitting UTF-8 or newline inside inline image is rejected.
	testing.expect(t, !inline_image_valid(text, {id = 1, start = img_start, end = img_start + 1, image_id = 99}))
	testing.expect(t, !inline_image_valid("a\nb", {id = 1, start = 0, end = 3, image_id = 99}))

	san := inline_image_sanitize({id = 1, start = 0, end = 1, image_id = 1, width = -5, height = math.nan_f32()})
	testing.expect_value(t, san.width, f32(0))
	testing.expect_value(t, san.height, f32(0))
}

@(test)
test_invoke_dispatches_text_link_through_same_handler :: proc(t: ^testing.T) {
	el := [1]Element{{info = {id = 1, role = "msg.body"}, kind = .Label, text = "See https://dagda.dev and @alice"}}
	frame, ok := resolve({elements = el[:]}, {400, 100})
	testing.expect(t, ok)
	defer frame_destroy(&frame)

	links := [2]Resolved_Text_Link{
		{spec = {id = 1, start = 4, end = 21, action_id = 101, role = "msg.link.docs", kind = .Link}},
		{spec = {id = 1, start = 26, end = 32, action_id = 102, role = "msg.mention.alice", kind = .Entity}},
	}
	frame.text_links = links[:]

	Hits :: struct {
		ids: [dynamic]Object_Id,
	}
	hits: Hits
	defer delete(hits.ids)
	handler :: proc(ud: rawptr, id: Object_Id, action: Action) -> bool {
		h := (^Hits)(ud)
		if action == .Activate && (id == 101 || id == 102) {
			append(&h.ids, id)
			return true
		}
		return false
	}

	testing.expect_value(t, invoke(frame, 101, .Activate, handler, &hits), Invoke_Result.Applied)
	testing.expect_value(t, invoke(frame, 102, .Activate, handler, &hits), Invoke_Result.Applied)
	testing.expect_value(t, invoke(frame, 999, .Activate, handler, &hits), Invoke_Result.Unknown_Object)
	testing.expect_value(t, invoke(frame, 1, .Activate, handler, &hits), Invoke_Result.Unsupported_Action)
	testing.expect_value(t, len(hits.ids), 2)
	testing.expect_value(t, hits.ids[0], Object_Id(101))
	testing.expect_value(t, hits.ids[1], Object_Id(102))

	// Links of a disabled parent must not be invokable.
	frame.elements[0].disabled = true
	testing.expect_value(t, invoke(frame, 101, .Activate, handler, &hits), Invoke_Result.Unsupported_Action)
	testing.expect_value(t, invoke(frame, 102, .Activate, handler, &hits), Invoke_Result.Unsupported_Action)
	testing.expect_value(t, len(hits.ids), 2)
}

@(test)
test_hover_style_sanitize_and_primary_rect :: proc(t: ^testing.T) {
	raw := Text_Style{
		bold               = true,
		italic             = true,
		font_size          = 32,
		font_family        = "mono",
		color              = Color{255, 200, 80, 255},
		background         = Color{40, 50, 60, 255},
		underline          = true,
		strikethrough      = true,
		background_radius  = 4,
		background_padding = 3,
	}
	san := text_link_hover_style_sanitize(raw)
	testing.expect(t, san.bold == nil)
	testing.expect(t, san.italic == nil)
	testing.expect(t, san.font_size == nil)
	testing.expect(t, san.font_family == nil)
	testing.expect(t, san.color != nil)
	testing.expect(t, san.background != nil)
	testing.expect_value(t, san.underline.? or_else false, true)
	testing.expect_value(t, san.strikethrough.? or_else false, true)
	testing.expect_value(t, san.background_radius.? or_else -1, f32(4))
	testing.expect_value(t, san.background_padding.? or_else -1, f32(3))

	r0 := Rect{x = 200, y = 10, width = 40, height = 20}
	r1 := Rect{x = 10, y = 30, width = 50, height = 20}
	rects := [2]Rect{r0, r1}
	lk := Resolved_Text_Link{bounds = {x = 10, y = 10, width = 230, height = 40}, has_bounds = true, rects = rects[:]}
	prim, ok := text_link_primary_rect(lk)
	testing.expect(t, ok)
	testing.expect_value(t, prim, r0)
}

@(test)
test_atomic_range_helpers_for_entity_and_inline_image :: proc(t: ^testing.T) {
	frame: Frame
	links := [2]Resolved_Text_Link{
		{spec = {id = 1, start = 0, end = 4, action_id = 10, kind = .Link}},
		{spec = {id = 1, start = 5, end = 11, action_id = 11, kind = .Entity}},
	}
	imgs := [1]Resolved_Inline_Image{
		{spec = {id = 1, start = 12, end = 15, image_id = 50}},
	}
	frame.text_links = links[:]
	frame.inline_images = imgs[:]

	// Plain .Link is NOT atomic.
	_, _, in_link := text_atomic_range_containing(frame, 1, 2)
	testing.expect(t, !in_link)

	// .Entity [5, 11) IS atomic.
	s, e, inside := text_atomic_range_containing(frame, 1, 7)
	testing.expect(t, inside)
	testing.expect_value(t, s, 5)
	testing.expect_value(t, e, 11)
	testing.expect_value(t, text_snap_outside_atomic(frame, 1, 7, -1), 5)
	testing.expect_value(t, text_snap_outside_atomic(frame, 1, 7, +1), 11)
	testing.expect_value(t, text_snap_outside_atomic(frame, 1, 7, 0), 5)
	testing.expect_value(t, text_snap_outside_atomic(frame, 1, 9, 0), 11)

	es, ee, eok := text_atomic_range_ending_at(frame, 1, 11)
	testing.expect(t, eok)
	testing.expect_value(t, es, 5)
	testing.expect_value(t, ee, 11)

	ss, se, sok := text_atomic_range_starting_at(frame, 1, 5)
	testing.expect(t, sok)
	testing.expect_value(t, ss, 5)
	testing.expect_value(t, se, 11)

	// Inline image [12, 15) IS atomic.
	is, ie, iin := text_atomic_range_containing(frame, 1, 13)
	testing.expect(t, iin)
	testing.expect_value(t, is, 12)
	testing.expect_value(t, ie, 15)

	lo, hi := text_expand_range_atomic(frame, 1, 7, 13)
	testing.expect_value(t, lo, 5)
	testing.expect_value(t, hi, 15)
}

// A hidden masked field (#347) has no atomic ranges: the caret moves over
// bullets by grapheme, so entity and image snapping never apply.
@(test)
test_atomic_ranges_ignored_while_masked_hidden :: proc(t: ^testing.T) {
	frame: Frame
	links := [1]Resolved_Text_Link{{spec = {id = 1, start = 5, end = 11, action_id = 11, kind = .Entity}}}
	imgs := [1]Resolved_Inline_Image{{spec = {id = 1, start = 12, end = 15, image_id = 50}}}
	masked := [1]Masked_Field{{id = 1}}
	frame.text_links = links[:]
	frame.inline_images = imgs[:]
	frame.masked_fields = masked[:]
	testing.expect(t, !text_has_atomic_ranges(frame, 1))
	testing.expect_value(t, text_snap_outside_atomic(frame, 1, 7, 0), 7)
	_, _, eok := text_atomic_range_ending_at(frame, 1, 11)
	testing.expect(t, !eok)
	_, _, sok := text_atomic_range_starting_at(frame, 1, 12)
	testing.expect(t, !sok)

	// Revealed: the ranges apply again.
	masked[0].revealed = true
	testing.expect(t, text_has_atomic_ranges(frame, 1))
	testing.expect_value(t, text_snap_outside_atomic(frame, 1, 7, 0), 5)
}

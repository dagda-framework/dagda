// Protocol-compliant stub helper for dagda/pdf tests and examples/pdf-view e2e
// before PR B's PDFium helper lands (and for deterministic fault injection:
// hangs, mid-reply crashes, corrupt frames, and artificial render delays).
//
// Parses the minimal generated PDF 1.4 fixtures (/MediaBox, /Rotate, /Encrypt,
// and `r g b rg x y w h re f` rectangle commands) and renders them to white-
// background RGBA8 using the exact `dagda/pdf/proto` wire format and limits.
package main

import "core:io"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/pdf/proto"

Rect_Draw :: struct {
	r, g, b:    u8,
	x, y, w, h: f32, // PDF coordinates (origin bottom-left)
}

Stub_Page :: struct {
	raw_w:  f32,
	raw_h:  f32,
	rotate: int, // 0, 90, 180, 270
	rects:  [dynamic]Rect_Draw,
}

Stub_Doc :: struct {
	id:    u64,
	pages: [dynamic]Stub_Page,
}

display_size :: proc(p: Stub_Page) -> dagda.Size {
	r := ((p.rotate % 360) + 360) % 360
	if r == 90 || r == 270 {
		return {p.raw_h, p.raw_w}
	}
	return {p.raw_w, p.raw_h}
}

destroy_doc :: proc(d: ^Stub_Doc) {
	for &p in d.pages {
		delete(p.rects)
	}
	delete(d.pages)
	d.pages = nil
}

// consume_flag_file returns true (and deletes path) if path exists.
consume_flag_file :: proc(path: string) -> bool {
	if len(path) == 0 || !os.exists(path) {
		return false
	}
	_ = os.remove(path)
	return true
}

env_str :: proc(name: string) -> string {
	v, ok := os.lookup_env(name, context.temp_allocator)
	return ok ? v : ""
}

env_int :: proc(name: string) -> int {
	v := env_str(name)
	if len(v) == 0 {
		return 0
	}
	n, ok := strconv.parse_int(v)
	return ok ? n : 0
}

parse_f32_token :: proc(s: string) -> (f32, bool) {
	v, ok := strconv.parse_f64(s)
	if !ok || math.is_nan(v) || math.is_inf(v) {
		return 0, false
	}
	return f32(v), true
}

parse_stream_rects :: proc(stream: string, out: ^[dynamic]Rect_Draw) {
	cur_r, cur_g, cur_b: u8 = 0, 0, 0
	it := stream
	for raw_line in strings.split_lines_iterator(&it) {
		line := strings.trim_space(raw_line)
		if len(line) == 0 {
			continue
		}
		fields := strings.fields(line, context.temp_allocator)
		if len(fields) == 4 && fields[3] == "rg" {
			rf, ok1 := parse_f32_token(fields[0])
			gf, ok2 := parse_f32_token(fields[1])
			bf, ok3 := parse_f32_token(fields[2])
			if ok1 && ok2 && ok3 {
				cur_r = u8(clamp(math.round(rf * 255.0), 0, 255))
				cur_g = u8(clamp(math.round(gf * 255.0), 0, 255))
				cur_b = u8(clamp(math.round(bf * 255.0), 0, 255))
			}
		} else if len(fields) >= 5 && fields[4] == "re" {
			xf, ok1 := parse_f32_token(fields[0])
			yf, ok2 := parse_f32_token(fields[1])
			wf, ok3 := parse_f32_token(fields[2])
			hf, ok4 := parse_f32_token(fields[3])
			if ok1 && ok2 && ok3 && ok4 {
				append(out, Rect_Draw{
					r = cur_r, g = cur_g, b = cur_b,
					x = xf, y = yf, w = wf, h = hf,
				})
			}
		}
	}
}

parse_pdf_file :: proc(path: string) -> (pages: [dynamic]Stub_Page, err: proto.Error) {
	info, serr := os.stat(path, context.temp_allocator)
	if serr != nil {
		return nil, .Not_Found
	}
	if info.size > i64(proto.DEFAULT_MAX_FILE_BYTES) {
		return nil, .Too_Large
	}
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		return nil, .Not_Found
	}
	defer delete(data)

	if len(data) < 5 || string(data[:5]) != "%PDF-" {
		return nil, .Not_A_Pdf
	}
	text := string(data)
	if strings.contains(text, "/Encrypt") {
		return nil, .Password_Required
	}
	if !strings.contains(text, "%%EOF") {
		return nil, .Damaged
	}

	// Collect object bodies by object number.
	obj_bodies := make(map[int]string, 16, context.temp_allocator)
	pos := 0
	for pos < len(text) {
		idx := strings.index(text[pos:], " 0 obj")
		if idx < 0 {
			break
		}
		num_end := pos + idx
		num_start := num_end
		for num_start > 0 && text[num_start - 1] >= '0' && text[num_start - 1] <= '9' {
			num_start -= 1
		}
		if num_start == num_end {
			pos = num_end + 6
			continue
		}
		obj_num, nok := strconv.parse_int(text[num_start:num_end])
		body_start := num_end + 6
		end_rel := strings.index(text[body_start:], "endobj")
		if !nok || end_rel < 0 {
			break
		}
		obj_bodies[obj_num] = text[body_start : body_start + end_rel]
		pos = body_start + end_rel + 6
	}

	// Extract /Type /Page objects in ascending object-number order.
	max_obj := 0
	for k in obj_bodies {
		if k > max_obj { max_obj = k }
	}
	for obj_num := 1; obj_num <= max_obj; obj_num += 1 {
		body, has := obj_bodies[obj_num]
		if !has {
			continue
		}
		if !strings.contains(body, "/Type /Page") || strings.contains(body, "/Type /Pages") {
			continue
		}
		mb_idx := strings.index(body, "/MediaBox")
		if mb_idx < 0 {
			continue
		}
		lb := strings.index_byte(body[mb_idx:], '[')
		rb := strings.index_byte(body[mb_idx:], ']')
		if lb < 0 || rb <= lb {
			continue
		}
		coords := strings.fields(body[mb_idx + lb + 1 : mb_idx + rb], context.temp_allocator)
		if len(coords) != 4 {
			continue
		}
		x0, ok0 := parse_f32_token(coords[0])
		y0, ok1 := parse_f32_token(coords[1])
		x1, ok2 := parse_f32_token(coords[2])
		y1, ok3 := parse_f32_token(coords[3])
		if !ok0 || !ok1 || !ok2 || !ok3 || !(x1 > x0) || !(y1 > y0) {
			continue
		}

		rot := 0
		if rot_idx := strings.index(body, "/Rotate"); rot_idx >= 0 {
			rest := strings.trim_space(body[rot_idx + 7:])
			rf := strings.fields(rest, context.temp_allocator)
			if len(rf) > 0 {
				if rv, rok := strconv.parse_int(rf[0]); rok {
					rot = rv
				}
			}
		}

		page := Stub_Page{
			raw_w  = x1 - x0,
			raw_h  = y1 - y0,
			rotate = rot,
		}

		if c_idx := strings.index(body, "/Contents"); c_idx >= 0 {
			rest := strings.trim_space(body[c_idx + 9:])
			cf := strings.fields(rest, context.temp_allocator)
			if len(cf) >= 3 && cf[1] == "0" && cf[2] == "R" {
				if cid, cok := strconv.parse_int(cf[0]); cok {
					if cbody, chas := obj_bodies[cid]; chas {
						if s_idx := strings.index(cbody, "stream"); s_idx >= 0 {
							after := cbody[s_idx + 6:]
							if len(after) > 0 && after[0] == '\r' { after = after[1:] }
							if len(after) > 0 && after[0] == '\n' { after = after[1:] }
							if e_idx := strings.index(after, "endstream"); e_idx >= 0 {
								parse_stream_rects(after[:e_idx], &page.rects)
							}
						}
					}
				}
			}
		}

		append(&pages, page)
		if u32(len(pages)) > proto.DEFAULT_MAX_PAGES {
			for &p in pages { delete(p.rects) }
			delete(pages)
			return nil, .Too_Large
		}
	}

	if len(pages) == 0 {
		delete(pages)
		return nil, .Damaged
	}
	return pages, .None
}

render_stub_page :: proc(p: Stub_Page, scale: f32, max_pixels: u64) -> (w, h: u32, rgba: []u8, err: proto.Error) {
	disp := display_size(p)
	rw, rh, ok := proto.compute_render_dimensions(disp, scale, max_pixels, proto.DEFAULT_MAX_AXIS_PX)
	if !ok {
		return 0, 0, nil, .Too_Large
	}

	// Render unrotated first, then apply /Rotate if needed.
	rot := ((p.rotate % 360) + 360) % 360
	uw := (rot == 90 || rot == 270) ? rh : rw
	uh := (rot == 90 || rot == 270) ? rw : rh
	unrot, aerr := make([]u8, int(uw) * int(uh) * 4)
	if aerr != nil {
		return 0, 0, nil, .Too_Large
	}
	// White opaque background.
	if len(unrot) > 0 {
		mem.set(raw_data(unrot), 255, len(unrot))
	}

	sx := f64(uw) / f64(p.raw_w)
	sy := f64(uh) / f64(p.raw_h)
	for rect in p.rects {
		// Convert PDF bottom-left (x, y, w, h) to top-down pixel rect.
		x0 := int(math.floor(f64(rect.x) * sx))
		x1 := int(math.ceil(f64(rect.x + rect.w) * sx))
		y_top_pt := f64(p.raw_h) - f64(rect.y + rect.h)
		y_bot_pt := f64(p.raw_h) - f64(rect.y)
		y0 := int(math.floor(y_top_pt * sy))
		y1 := int(math.ceil(y_bot_pt * sy))
		x0 = clamp(x0, 0, int(uw))
		x1 = clamp(x1, 0, int(uw))
		y0 = clamp(y0, 0, int(uh))
		y1 = clamp(y1, 0, int(uh))
		if x0 >= x1 || y0 >= y1 {
			continue
		}
		first_row := unrot[y0 * int(uw) * 4 + x0 * 4 : y0 * int(uw) * 4 + x1 * 4]
		for px in 0 ..< (x1 - x0) {
			off := px * 4
			first_row[off + 0] = rect.r
			first_row[off + 1] = rect.g
			first_row[off + 2] = rect.b
			first_row[off + 3] = 255
		}
		for py in (y0 + 1) ..< y1 {
			dst := unrot[py * int(uw) * 4 + x0 * 4 : py * int(uw) * 4 + x1 * 4]
			copy(dst, first_row)
		}
	}

	if rot == 0 {
		return rw, rh, unrot, .None
	}
	defer delete(unrot)

	out, aerr2 := make([]u8, int(rw) * int(rh) * 4)
	if aerr2 != nil {
		return 0, 0, nil, .Too_Large
	}
	for uy in 0 ..< int(uh) {
		for ux in 0 ..< int(uw) {
			rx, ry: int
			switch rot {
			case 90:
				rx = int(uh) - 1 - uy
				ry = ux
			case 180:
				rx = int(uw) - 1 - ux
				ry = int(uh) - 1 - uy
			case 270:
				rx = uy
				ry = int(uw) - 1 - ux
			}
			src := (uy * int(uw) + ux) * 4
			dst := (ry * int(rw) + rx) * 4
			out[dst + 0] = unrot[src + 0]
			out[dst + 1] = unrot[src + 1]
			out[dst + 2] = unrot[src + 2]
			out[dst + 3] = unrot[src + 3]
		}
	}
	return rw, rh, out, .None
}

main :: proc() {
	r := os.to_reader(os.stdin)
	w := os.to_writer(os.stdout)

	docs: [dynamic]Stub_Doc
	defer {
		for &d in docs { destroy_doc(&d) }
		delete(docs)
	}
	next_doc: u64 = 1

	for {
		free_all(context.temp_allocator)
		req, st := proto.read_request(r, proto.DEFAULT_LIMITS, context.allocator)
		if st != .Ok {
			return
		}
		defer proto.request_destroy(&req, context.allocator)

		mode := env_str("DAGDA_PDF_STUB_MODE")
		hang_flag := env_str("DAGDA_PDF_STUB_HANG_ONCE")
		crash_flag := env_str("DAGDA_PDF_STUB_CRASH_ONCE")
		corrupt_flag := env_str("DAGDA_PDF_STUB_CORRUPT_ONCE")
		delay_ms := env_int("DAGDA_PDF_STUB_DELAY_MS")

		switch v in req {
		case proto.Req_Quit:
			return

		case proto.Req_Close:
			for &d, i in docs {
				if d.id == v.doc {
					destroy_doc(&d)
					unordered_remove(&docs, i)
					break
				}
			}

		case proto.Req_Open:
			if mode == "hang_open" || consume_flag_file(hang_flag) {
				for { time.sleep(100 * time.Millisecond) }
			}
			if mode == "crash_open" || consume_flag_file(crash_flag) {
				partial := [3]u8{0x10, 0x00, 0x00}
				_, _ = io.write(w, partial[:])
				os.exit(1)
			}
			if mode == "corrupt_open" || consume_flag_file(corrupt_flag) {
				// Invalid Frame_Kind (250) followed by staying alive: client MUST
				// kill & reap this helper and never read this pipe again.
				bad := [8]u8{3, 0, 0, 0, 250, 1, 2, 3}
				_, _ = io.write(w, bad[:])
				continue
			}

			pages, perr := parse_pdf_file(v.path)
			if perr != .None {
				_ = proto.write_reply(w, proto.Rep_Error{req_id = v.req_id, code = perr})
				continue
			}
			doc_id := next_doc
			next_doc += 1
			append(&docs, Stub_Doc{id = doc_id, pages = pages})
			_ = proto.write_reply(w, proto.Rep_Opened{
				req_id     = v.req_id,
				doc        = doc_id,
				page_count = u32(len(pages)),
			})

		case proto.Req_Page_Info:
			found: ^Stub_Doc
			for &d in docs {
				if d.id == v.doc { found = &d; break }
			}
			if found == nil {
				_ = proto.write_reply(w, proto.Rep_Error{req_id = v.req_id, code = .Not_Found})
				continue
			}
			sizes := make([]dagda.Size, len(found.pages), context.temp_allocator)
			for p, i in found.pages {
				sizes[i] = display_size(p)
			}
			_ = proto.write_reply(w, proto.Rep_Pages{
				req_id   = v.req_id,
				sizes_pt = sizes,
			})

		case proto.Req_Render:
			if mode == "hang_render" || consume_flag_file(hang_flag) {
				for { time.sleep(100 * time.Millisecond) }
			}
			if mode == "crash_render" || consume_flag_file(crash_flag) {
				partial := [3]u8{0x20, 0x00, 0x00}
				_, _ = io.write(w, partial[:])
				os.exit(1)
			}
			if mode == "corrupt_render" || consume_flag_file(corrupt_flag) {
				bad := [8]u8{3, 0, 0, 0, 250, 9, 9, 9}
				_, _ = io.write(w, bad[:])
				continue
			}
			if delay_ms > 0 {
				time.sleep(time.Duration(delay_ms) * time.Millisecond)
			}

			found: ^Stub_Doc
			for &d in docs {
				if d.id == v.doc { found = &d; break }
			}
			if found == nil {
				_ = proto.write_reply(w, proto.Rep_Error{req_id = v.req_id, code = .Not_Found})
				continue
			}
			if int(v.page) >= len(found.pages) {
				_ = proto.write_reply(w, proto.Rep_Error{req_id = v.req_id, code = .Not_Found})
				continue
			}
			rw, rh, rgba, rerr := render_stub_page(found.pages[v.page], v.scale, v.max_pixels)
			if rerr != .None {
				_ = proto.write_reply(w, proto.Rep_Error{req_id = v.req_id, code = rerr})
				continue
			}
			defer delete(rgba)
			_ = proto.write_reply(w, proto.Rep_Rendered{
				req_id = v.req_id,
				width  = rw,
				height = rh,
				rgba   = rgba,
			})
		}
	}
}

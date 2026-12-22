package sdlhost

import "base:runtime"
import "core:sync"
import "core:time"
import "dagda:dagda/icons"

// Asynchronous image decode, async SVG rasterization, and the decoded-image
// memory cap (#343, #344).
//
// An Image_Source with async = true is decoded on a worker thread the
// first time it is drawn. Until then its cache entry is pending and paints
// its placeholder colour over the element's whole box. The host copies the
// source bytes before handing them over, so the app may replace or free its
// bytes at any rebuild. The worker decodes, downscales and builds mips with
// image_decode_processed, which never touches SDL, then calls
// request_rebuild. On the host thread the next rebuild (host_rebuild_frame,
// before the view or canvas builder runs) swaps the result into the cache,
// uploads a texture for a nearest image, and calls App.on_image.
//
// SVG target-size/tint/density rasterization misses (#344) run on the same
// worker pool against the cached, read-only parsed Svg_Doc, so the host
// thread never blocks on SVG rasterization.
//
// The cache holds every decoded image (nearest, smooth, synchronous,
// asynchronous, animated, and SVG raster variants) under
// App.image_cache_max_bytes, default IMAGE_CACHE_DEFAULT_MAX_BYTES.
//
// Headless runs (--snap, --tree, --final-frame) wait for every pending
// decode and SVG raster job the first frame starts, so a snapshot shows the
// crisp decoded pixels.

IMAGE_CACHE_DEFAULT_MAX_BYTES :: i64(256 * 1024 * 1024)
IMAGE_HEADLESS_DECODE_TIMEOUT :: 60 * time.Second

@(private = "package")
Image_Job_Kind :: enum {
	Decode,
	Svg_Raster,
}

@(private = "package")
Image_Decode_Job :: struct {
	kind:       Image_Job_Kind,
	src:        Image_Source, // .Decode: bytes is a heap copy owned by the job
	token:      u64,
	max_pixels: i64,
	// .Svg_Raster:
	svg_id:     u64,
	svg_doc:    ^Svg_Doc, // retained ref owned by the job
	svg_key:    Svg_Raster_Key,
}

@(private = "package")
Image_Decode_Result :: struct {
	kind:         Image_Job_Kind,
	id, token:    u64,
	ok:           bool,
	smooth:       bool,
	dec:          Decoded_Image,
	// .Svg_Raster:
	svg_key:      Svg_Raster_Key,
	svg_doc:      ^Svg_Doc, // retained until the host consumes or discards this result
	svg_pixels:   []u8, // heap-allocated RGBA8
	svg_below255: bool,
	svg_above0:   bool,
}

// Image_Decoder tracks in-flight and completed async image decodes and SVG
// rasterizations running on the host's shared Task_Pool (#343, #344, #160).
// Shared by the host and submitted Image_Tasks and freed by the last to let go.
@(private = "package")
Image_Decoder :: struct {
	mu:        sync.Mutex,
	done:      [dynamic]Image_Decode_Result,
	in_flight: int,
	refs:      int,
	closed:    bool,
}

@(private = "file")
Image_Task :: struct {
	decoder:   ^Image_Decoder,
	job:       Image_Decode_Job,
	ran:       bool,
	job_freed: bool,
}

// Image_Async is the host's #343/#344 state.
@(private = "package")
Image_Async :: struct {
	decoder:    ^Image_Decoder,
	next_token: u64,
	draw_tick:  u64,
	anim_count: int, // #344: cached animated images; zero skips all per-frame animation work
	svg_count:  int, // #344: cached SVG images; zero skips per-frame SVG variant pruning
}

// image_frame_begin marks the start of a painted frame for the cache's
// least-recently-drawn order and prunes stale SVG raster variants.
@(private = "package")
image_frame_begin :: proc(h: ^Host) {
	h.image_async.draw_tick += 1
	if h.image_async.svg_count > 0 {
		svg_prune_stale_variants(h)
	}
}

@(private = "file")
image_job_free :: proc(job: ^Image_Decode_Job) {
	switch job.kind {
	case .Decode:
		delete(job.src.bytes, runtime.heap_allocator())
	case .Svg_Raster:
		svg_doc_release(job.svg_doc)
	}
	job^ = {}
}

@(private = "file")
image_result_free :: proc(res: ^Image_Decode_Result) {
	switch res.kind {
	case .Decode:
		decoded_image_free(&res.dec)
	case .Svg_Raster:
		svg_doc_release(res.svg_doc)
		delete(res.svg_pixels, runtime.heap_allocator())
	}
	res^ = {}
}

@(private = "file")
image_decoder_release_locked :: proc(d: ^Image_Decoder) -> (last: bool) {
	d.refs -= 1
	return d.refs == 0
}

@(private = "file")
image_decoder_free :: proc(d: ^Image_Decoder) {
	a := runtime.heap_allocator()
	for &res in d.done { image_result_free(&res) }
	delete(d.done)
	free(d, a)
}

@(private = "file")
image_task_work :: proc(raw_job: rawptr, cancel: ^Task_Cancel) {
	it := (^Image_Task)(raw_job)
	d := it.decoder
	it.ran = true
	heap := runtime.heap_allocator()

	sync.mutex_lock(&d.mu)
	closed := d.closed
	sync.mutex_unlock(&d.mu)
	if closed || task_is_canceled(cancel) {
		image_job_free(&it.job)
		it.job_freed = true
		sync.mutex_lock(&d.mu)
		d.in_flight -= 1
		sync.mutex_unlock(&d.mu)
		return
	}

	res: Image_Decode_Result
	switch it.job.kind {
	case .Decode:
		dec, ok := image_decode_processed(it.job.src, it.job.max_pixels, heap)
		res = {kind = .Decode, id = it.job.src.id, token = it.job.token, ok = ok, smooth = it.job.src.sampling == .Smooth, dec = dec}
	case .Svg_Raster:
		px, ok := svg_rasterize_doc(it.job.svg_doc, it.job.svg_key.w, it.job.svg_key.h, it.job.svg_key.tint, it.job.max_pixels, heap)
		b255, a0: bool
		if ok {
			b255, a0 = image_alpha_flags(px)
		}
		res = {
			kind         = .Svg_Raster,
			id           = it.job.svg_id,
			ok           = ok,
			svg_key      = it.job.svg_key,
			svg_doc      = it.job.svg_doc,
			svg_pixels   = px,
			svg_below255 = b255,
			svg_above0   = a0,
		}
		it.job.svg_doc = nil // transfer the job reference to the result
	}
	image_job_free(&it.job)
	it.job_freed = true

	sync.mutex_lock(&d.mu)
	if d.closed {
		image_result_free(&res)
	} else if _, err := append(&d.done, res); err != nil {
		image_result_free(&res)
	}
	d.in_flight -= 1
	sync.mutex_unlock(&d.mu)
}

@(private = "file")
image_task_deliver :: proc(_: rawptr, raw_job: rawptr) -> bool {
	it := (^Image_Task)(raw_job)
	d := it.decoder
	sync.mutex_lock(&d.mu)
	has_done := !d.closed && len(d.done) > 0
	sync.mutex_unlock(&d.mu)
	return has_done
}

@(private = "file")
image_task_cleanup :: proc(_: rawptr, raw_job: rawptr) {
	it := (^Image_Task)(raw_job)
	d := it.decoder
	if !it.job_freed {
		image_job_free(&it.job)
		it.job_freed = true
	}
	sync.mutex_lock(&d.mu)
	if !it.ran {
		d.in_flight -= 1
	}
	last := image_decoder_release_locked(d)
	sync.mutex_unlock(&d.mu)
	if last {
		image_decoder_free(d)
	}
	free(it, runtime.heap_allocator())
}

// image_decoder_get returns the host's decoder, creating it on first use.
@(private = "package")
image_decoder_get :: proc(h: ^Host) -> ^Image_Decoder {
	if h.image_async.decoder != nil {
		return h.image_async.decoder
	}
	a := runtime.heap_allocator()
	d, err := new(Image_Decoder, a)
	if err != nil {
		return nil
	}
	d.done = make([dynamic]Image_Decode_Result, a)
	d.refs = 1
	h.image_async.decoder = d
	return d
}

// image_decoder_enqueue submits an image decode or SVG raster job to the
// host's shared Task_Pool (#160).
@(private = "package")
image_decoder_enqueue :: proc(h: ^Host, d: ^Image_Decoder, job: Image_Decode_Job) -> bool {
	p := host_task_pool(h)
	if p == nil {
		return false
	}
	heap := runtime.heap_allocator()
	it, ierr := new(Image_Task, heap)
	if ierr != nil {
		return false
	}
	it^ = {decoder = d, job = job}
	sync.mutex_lock(&d.mu)
	if d.closed {
		sync.mutex_unlock(&d.mu)
		free(it, heap)
		return false
	}
	d.in_flight += 1
	d.refs += 1
	sync.mutex_unlock(&d.mu)

	tid := task_pool_submit_priority(p, {
		work    = image_task_work,
		deliver = image_task_deliver,
		cleanup = image_task_cleanup,
		job     = it,
	})
	if tid == 0 {
		sync.mutex_lock(&d.mu)
		d.in_flight -= 1
		last := image_decoder_release_locked(d)
		sync.mutex_unlock(&d.mu)
		free(it, heap)
		if last {
			image_decoder_free(d)
		}
		return false
	}
	return true
}

// image_load_processed loads a #343/#344 source into the cache: decoded now,
// or pending with its placeholder while a worker decodes it.
@(private = "package")
image_load_processed :: proc(h: ^Host, src: Image_Source) -> Cached_Image {
	heap := runtime.heap_allocator()
	max_pix := image_max_pixels(h)
	item: Cached_Image
	if src.async {
		d := image_decoder_get(h)
		if d != nil {
			bytes, berr := make([]u8, len(src.bytes), heap)
			placeholder, perr := make([]u8, 4, heap)
			if berr == nil && perr == nil {
				copy(bytes, src.bytes)
				job_src := src
				job_src.bytes = bytes
				h.image_async.next_token += 1
				token := h.image_async.next_token
				if image_decoder_enqueue(h, d, {kind = .Decode, src = job_src, token = token, max_pixels = max_pix}) {
					c := src.placeholder
					placeholder[0], placeholder[1], placeholder[2], placeholder[3] = c.r, c.g, c.b, c.a
					item = {
						id = src.id, width = 1, height = 1, pixels = placeholder, scale = 1,
						pending = true, heap = true, token = token, bytes = i64(len(bytes)) + 4,
						has_alpha_below_255 = c.a < 255, has_alpha_above_0 = c.a > 0,
					}
				} else {
					delete(bytes, heap)
					delete(placeholder, heap)
				}
			} else {
				delete(bytes, heap)
				delete(placeholder, heap)
			}
		}
	}
	if !item.pending {
		// Synchronous on host thread: use tracking-visible context.allocator.
		dec, ok := image_decode_processed(src, max_pix, context.allocator)
		if !ok {
			return {}
		}
		item = image_item_from_decoded(h, src.id, src.sampling == .Smooth, &dec)
		if !image_item_ready(item) {
			return {}
		}
	}
	item.last_use = h.image_async.draw_tick
	if _, err := append(&h.image_cache, item); err != nil {
		cached_image_free(&item)
		return {}
	}
	if item.anim != nil {
		h.image_async.anim_count += 1
	}
	if item.svg != nil {
		h.image_async.svg_count += 1
	}
	image_cache_enforce_cap(h)
	return item
}

// image_item_from_decoded turns a decode into a cache entry, taking its
// buffers. A nearest raster image gets a texture for the Stretch and Fit path.
@(private = "package")
image_item_from_decoded :: proc(h: ^Host, id: u64, smooth: bool, dec: ^Decoded_Image) -> Cached_Image {
	alloc := dec.allocator.procedure != nil ? dec.allocator : context.allocator
	is_heap := alloc.procedure == runtime.heap_allocator().procedure
	if dec.svg != nil {
		doc_bytes := dec.svg.doc != nil ? dec.svg.doc.bytes : 0
		item := Cached_Image{
			id = id, width = dec.width, height = dec.height, scale = dec.scale,
			pixels = dec.pixels, mip_levels = 1, heap = is_heap,
			has_alpha_below_255 = dec.below_255, has_alpha_above_0 = dec.above_0,
			bytes = i64(len(dec.pixels)) + doc_bytes,
			svg = dec.svg,
		}
		dec^ = {}
		return item
	}
	if len(dec.frames) > 0 {
		anim := image_anim_create(dec.frames, dec.loop_count, alloc)
		if anim == nil {
			decoded_image_free(dec)
			return {}
		}
		item := Cached_Image{
			id = id, width = dec.width, height = dec.height, scale = dec.scale,
			pixels = anim.frames[0].pixels, mips = anim.frames[0].mips,
			mip_levels = max(anim.frames[0].mip_levels, 1),
			smooth = smooth, heap = is_heap,
			has_alpha_below_255 = anim.frames[0].below_255,
			has_alpha_above_0 = anim.frames[0].above_0,
			bytes = image_anim_bytes(anim),
			anim = anim,
		}
		dec^ = {}
		if !smooth {
			item.texture = upload_rgba(h.renderer, item.width, item.height, item.pixels)
			if item.texture == nil {
				cached_image_free(&item)
				return {}
			}
			item.bytes += i64(item.width) * i64(item.height) * 4
		}
		return item
	}
	item := Cached_Image{
		id = id, width = dec.width, height = dec.height, scale = dec.scale,
		pixels = dec.pixels, mips = dec.mips, mip_levels = max(dec.mip_levels, 1),
		smooth = smooth, heap = is_heap,
		has_alpha_below_255 = dec.below_255, has_alpha_above_0 = dec.above_0,
		bytes = i64(len(dec.pixels)) + i64(len(dec.mips)),
	}
	dec^ = {}
	if !smooth {
		item.texture = upload_rgba(h.renderer, item.width, item.height, item.pixels)
		if item.texture == nil {
			cached_image_free(&item)
			return {}
		}
		item.bytes += i64(item.width) * i64(item.height) * 4
	}
	return item
}

// image_async_drain moves finished decodes and SVG raster variants into the
// cache. It runs on the host thread at the start of each rebuild, so on_image
// and the builder that follows see the new state. Without a decoder it does nothing.
@(private = "package")
image_async_drain :: proc(h: ^Host) -> (changed: bool) {
	d := h.image_async.decoder
	if d == nil {
		return false
	}
	sync.mutex_lock(&d.mu)
	if len(d.done) == 0 {
		sync.mutex_unlock(&d.mu)
		return false
	}
	heap := runtime.heap_allocator()
	results := d.done
	d.done = make([dynamic]Image_Decode_Result, heap)
	sync.mutex_unlock(&d.mu)
	defer delete(results)

	for &res in results {
		switch res.kind {
		case .Svg_Raster:
			defer image_result_free(&res)
			entry: ^Cached_Image
			for &item in h.image_cache {
				if item.id == res.id && item.svg != nil && item.svg.doc == res.svg_doc {
					entry = &item
					break
				}
			}
			if entry == nil {
				continue
			}
			svg := entry.svg
			for i := len(svg.pending_keys) - 1; i >= 0; i -= 1 {
				if svg.pending_keys[i] == res.svg_key {
					unordered_remove(&svg.pending_keys, i)
				}
			}
			if !res.ok || len(res.svg_pixels) == 0 {
				continue
			}
			// A new raster can change what a clean tile shows (#363).
			entry.frame_revision += 1
			dup := false
			for &r in svg.rasters {
				if r.key == res.svg_key {
					r.last_use = h.image_async.draw_tick
					dup = true
					break
				}
			}
			if dup {
				continue
			}
			rbytes := i64(len(res.svg_pixels))
			raster := Svg_Raster{
				key       = res.svg_key,
				pixels    = res.svg_pixels,
				below_255 = res.svg_below255,
				above_0   = res.svg_above0,
				last_use  = h.image_async.draw_tick,
				bytes     = rbytes,
			}
			if _, aerr := append(&svg.rasters, raster); aerr != nil {
				continue
			}
			res.svg_pixels = nil
			entry.bytes += rbytes
			entry.last_use = h.image_async.draw_tick
			changed = true

		case .Decode:
			idx := -1
			for item, i in h.image_cache {
				if item.id == res.id && item.pending && item.token == res.token {
					idx = i
					break
				}
			}
			listed := false
			for src in h.app.images {
				if len(src.bytes) != 0 && src.id == res.id {
					listed = true
					break
				}
			}
			if idx < 0 || !listed {
				decoded_image_free(&res.dec)
				continue
			}
			old := &h.image_cache[idx]
			last_use := old.last_use
			item: Cached_Image
			if res.ok {
				item = image_item_from_decoded(h, res.id, res.smooth, &res.dec)
			}
			decoded_image_free(&res.dec)
			ok := image_item_ready(item)
			if !ok {
				item = {id = res.id, failed = true}
			}
			item.last_use = last_use
			if old.anim != nil && h.image_async.anim_count > 0 {
				h.image_async.anim_count -= 1
			}
			if old.svg != nil && h.image_async.svg_count > 0 {
				h.image_async.svg_count -= 1
			}
			cached_image_free(old)
			old^ = item
			if item.anim != nil {
				h.image_async.anim_count += 1
			}
			if item.svg != nil {
				h.image_async.svg_count += 1
			}
			changed = true
			if h.app.on_image != nil {
				h.app.on_image(h.app.user_data, res.id, item.width, item.height, ok)
			}
		}
	}
	if changed {
		svg_prune_stale_variants(h)
		image_cache_enforce_cap(h)
	}
	return changed
}

// image_async_busy reports decodes or SVG raster jobs queued, running or not yet drained.
@(private = "package")
image_async_busy :: proc(h: ^Host) -> bool {
	d := h.image_async.decoder
	if d == nil {
		return false
	}
	sync.mutex_lock(&d.mu)
	defer sync.mutex_unlock(&d.mu)
	return d.in_flight > 0 || len(d.done) > 0
}

// image_async_wait waits up to timeout for every queued decode and SVG raster job to finish.
@(private = "package")
image_async_wait :: proc(h: ^Host, timeout: time.Duration) -> bool {
	d := h.image_async.decoder
	if d == nil {
		return true
	}
	deadline := time.tick_now()
	for {
		sync.mutex_lock(&d.mu)
		idle := d.in_flight == 0
		sync.mutex_unlock(&d.mu)
		if idle {
			return true
		}
		if time.tick_since(deadline) > timeout {
			return false
		}
		time.sleep(time.Millisecond)
	}
}

// image_async_settle is the headless wait: paint the first frame so it
// asks for its images and SVG target sizes, wait for their worker jobs, and
// rebuild with them until nothing is pending. Apps with no async or SVG images
// do nothing here.
@(private = "package")
image_async_settle :: proc(h: ^Host) -> bool {
	needs_settle := false
	for src in h.app.images {
		if len(src.bytes) != 0 && (src.async || src.format == .SVG) {
			needs_settle = true
			break
		}
	}
	if !needs_settle {
		for g in h.app.graphics {
			if icons.is_icon_image_id(g.image_id) {
				needs_settle = true
				break
			}
		}
	}
	if !needs_settle {
		for bs in h.app.button_styles {
			if icons.is_icon_image_id(bs.style.icon_image_id) {
				needs_settle = true
				break
			}
		}
	}
	if !needs_settle {
		for mi in h.app.menu_icons {
			if mi.icon != .None {
				needs_settle = true
				break
			}
		}
	}
	if !needs_settle {
		return true
	}
	for _ in 0 ..< 8 {
		host_draw(h)
		pending := false
		for item in h.image_cache {
			if item.pending {
				pending = true
				break
			}
		}
		if !pending && !image_async_busy(h) {
			return true
		}
		if !image_async_wait(h, IMAGE_HEADLESS_DECODE_TIMEOUT) {
			return true
		}
		if !host_rebuild_frame(h) {
			return false
		}
	}
	return true
}

// image_async_destroy closes the decoder, joins the host's shared task pool if
// still active (for tests that destroy the image cache directly), and releases
// the host's reference to the decoder.
@(private = "package")
image_async_destroy :: proc(h: ^Host) {
	d := h.image_async.decoder
	if d == nil {
		return
	}
	h.image_async.decoder = nil
	sync.mutex_lock(&d.mu)
	d.closed = true
	for &res in d.done { image_result_free(&res) }
	clear(&d.done)
	sync.mutex_unlock(&d.mu)

	if h.tasks.pool != nil {
		host_tasks_destroy(h)
	}

	sync.mutex_lock(&d.mu)
	last := image_decoder_release_locked(d)
	sync.mutex_unlock(&d.mu)
	if last {
		image_decoder_free(d)
	}
}

// image_cache_max_bytes is App.image_cache_max_bytes, or the default.
// Negative means no cap.
@(private = "package")
image_cache_max_bytes :: proc(h: ^Host) -> i64 {
	cap := h.app.image_cache_max_bytes
	if cap == 0 {
		return IMAGE_CACHE_DEFAULT_MAX_BYTES
	}
	return cap
}

// image_cache_enforce_cap drops least recently drawn SVG raster variants and
// whole image entries while the cache is over its cap. Entries drawn in the
// latest frame, pending entries, and variants drawn or drained this tick stay
// resident even if their working set exceeds the cap.
@(private = "package")
image_cache_enforce_cap :: proc(h: ^Host) {
	cap := image_cache_max_bytes(h)
	if cap < 0 {
		return
	}
	heap := runtime.heap_allocator()
	tick := h.image_async.draw_tick

	// Enforce per-SVG variant count cap first (preferring older frames).
	if h.image_async.svg_count > 0 {
		for &item in h.image_cache {
			svg := item.svg
			if svg == nil {
				continue
			}
			for len(svg.rasters) > SVG_MAX_CACHED_VARIANTS {
				victim := 0
				oldest := svg.rasters[0].last_use
				for r, i in svg.rasters {
					if r.last_use < oldest {
						oldest = r.last_use
						victim = i
					}
				}
				if oldest >= tick { break }
				item.bytes = max(item.bytes - svg.rasters[victim].bytes, 0)
				delete(svg.rasters[victim].pixels, heap)
				unordered_remove(&svg.rasters, victim)
			}
		}
	}

	total: i64 = 0
	for item in h.image_cache {
		total += item.bytes
	}
	for total > cap {
		// Candidate 1: oldest SVG raster variant from a previous frame.
		svg_entry_idx := -1
		svg_var_idx := -1
		svg_oldest := max(u64)
		if h.image_async.svg_count > 0 {
			for item, ei in h.image_cache {
				if item.svg == nil {
					continue
				}
				for r, vi in item.svg.rasters {
					if r.last_use >= tick {
						continue
					}
					if svg_entry_idx < 0 || r.last_use < svg_oldest {
						svg_entry_idx = ei
						svg_var_idx = vi
						svg_oldest = r.last_use
					}
				}
			}
		}

		// Candidate 2: oldest whole cache entry from a previous frame.
		victim := -1
		oldest := max(u64)
		for item, i in h.image_cache {
			if item.pending || item.last_use >= tick {
				continue
			}
			if victim < 0 || item.last_use < oldest {
				victim = i
				oldest = item.last_use
			}
		}

		if svg_entry_idx >= 0 && (victim < 0 || svg_oldest <= oldest) {
			entry := &h.image_cache[svg_entry_idx]
			rb := entry.svg.rasters[svg_var_idx].bytes
			entry.bytes = max(entry.bytes - rb, 0)
			total = max(total - rb, 0)
			delete(entry.svg.rasters[svg_var_idx].pixels, heap)
			unordered_remove(&entry.svg.rasters, svg_var_idx)
			continue
		}
		if victim >= 0 {
			total = max(total - h.image_cache[victim].bytes, 0)
			if h.image_cache[victim].anim != nil && h.image_async.anim_count > 0 {
				h.image_async.anim_count -= 1
			}
			if h.image_cache[victim].svg != nil && h.image_async.svg_count > 0 {
				h.image_async.svg_count -= 1
			}
			cached_image_free(&h.image_cache[victim])
			unordered_remove(&h.image_cache, victim)
			continue
		}

		return
	}
}

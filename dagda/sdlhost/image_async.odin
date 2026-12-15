package sdlhost

import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"

// Asynchronous image decode and the decoded-image memory cap (#343).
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
// The cache holds every decoded image (nearest, smooth, synchronous or
// asynchronous) under App.image_cache_max_bytes, default
// IMAGE_CACHE_DEFAULT_MAX_BYTES. When a new entry takes it over the cap,
// the least recently drawn entries are dropped, never one drawn in the
// latest frame and never a pending one. A dropped image decodes again the
// next time it is drawn.
//
// Headless runs (--snap, --tree, --final-frame) wait for every pending
// decode the first frame starts, so a snapshot shows the decoded pixels.

IMAGE_CACHE_DEFAULT_MAX_BYTES :: i64(256 * 1024 * 1024)
IMAGE_DECODE_WORKERS :: 2
IMAGE_HEADLESS_DECODE_TIMEOUT :: 60 * time.Second

@(private = "package")
Image_Decode_Job :: struct {
	src:   Image_Source, // bytes: a heap copy owned by the job
	token: u64,
}

@(private = "package")
Image_Decode_Result :: struct {
	id, token: u64,
	ok:        bool,
	smooth:    bool,
	dec:       Decoded_Image,
}

// Image_Decoder is shared by the host and its workers and freed by the
// last of them to let go (refs).
@(private = "package")
Image_Decoder :: struct {
	mu:      sync.Mutex,
	cond:    sync.Cond,
	jobs:    [dynamic]Image_Decode_Job,
	done:    [dynamic]Image_Decode_Result,
	busy:    int,
	workers: int,
	refs:    int,
	closed:  bool,
	rebuild: Rebuild_Handle,
}

// Image_Async is the host's #343/#344 state.
@(private = "package")
Image_Async :: struct {
	decoder:    ^Image_Decoder,
	next_token: u64,
	draw_tick:  u64,
	anim_count: int, // #344: cached animated images; zero skips all per-frame animation work
}

// image_frame_begin marks the start of a painted frame for the cache's
// least-recently-drawn order.
@(private = "package")
image_frame_begin :: proc(h: ^Host) {
	h.image_async.draw_tick += 1
}

@(private = "file")
image_job_free :: proc(job: ^Image_Decode_Job) {
	delete(job.src.bytes, runtime.heap_allocator())
	job^ = {}
}

@(private = "file")
image_decoder_release_locked :: proc(d: ^Image_Decoder) -> (last: bool) {
	d.refs -= 1
	return d.refs == 0
}

@(private = "file")
image_decoder_free :: proc(d: ^Image_Decoder) {
	a := runtime.heap_allocator()
	for &job in d.jobs { image_job_free(&job) }
	for &res in d.done { decoded_image_free(&res.dec) }
	delete(d.jobs)
	delete(d.done)
	free(d, a)
}

@(private = "file")
image_decode_worker :: proc(data: rawptr) {
	d := (^Image_Decoder)(data)
	for {
		sync.mutex_lock(&d.mu)
		for !d.closed && len(d.jobs) == 0 {
			sync.cond_wait(&d.cond, &d.mu)
		}
		if d.closed {
			last := image_decoder_release_locked(d)
			sync.mutex_unlock(&d.mu)
			if last { image_decoder_free(d) }
			return
		}
		job := d.jobs[0]
		ordered_remove(&d.jobs, 0)
		d.busy += 1
		sync.mutex_unlock(&d.mu)

		dec, ok := image_decode_processed(job.src)
		res := Image_Decode_Result{id = job.src.id, token = job.token, ok = ok, smooth = job.src.sampling == .Smooth, dec = dec}
		image_job_free(&job)

		sync.mutex_lock(&d.mu)
		d.busy -= 1
		closed := d.closed
		rebuild := d.rebuild
		if closed {
			decoded_image_free(&res.dec)
		} else if _, err := append(&d.done, res); err != nil {
			decoded_image_free(&res.dec)
		}
		sync.mutex_unlock(&d.mu)
		if !closed {
			_ = request_rebuild(rebuild)
		}
	}
}

// image_decoder_get returns the host's decoder, creating it on first use.
@(private = "file")
image_decoder_get :: proc(h: ^Host) -> ^Image_Decoder {
	if h.image_async.decoder != nil {
		return h.image_async.decoder
	}
	a := runtime.heap_allocator()
	d, err := new(Image_Decoder, a)
	if err != nil {
		return nil
	}
	d.jobs = make([dynamic]Image_Decode_Job, a)
	d.done = make([dynamic]Image_Decode_Result, a)
	d.refs = 1
	d.rebuild = h.rebuild
	h.image_async.decoder = d
	return d
}

// image_decoder_enqueue hands a job to the workers, starting one when all
// are busy and there are fewer than IMAGE_DECODE_WORKERS.
@(private = "file")
image_decoder_enqueue :: proc(d: ^Image_Decoder, job: Image_Decode_Job) -> bool {
	sync.mutex_lock(&d.mu)
	if _, err := append(&d.jobs, job); err != nil {
		sync.mutex_unlock(&d.mu)
		return false
	}
	start := d.workers < IMAGE_DECODE_WORKERS && d.workers <= d.busy + len(d.jobs) - 1
	if start {
		d.workers += 1
		d.refs += 1
	}
	sync.cond_signal(&d.cond)
	sync.mutex_unlock(&d.mu)
	if start {
		// The Thread record is freed by the worker itself (self_cleanup),
		// so it must come from a thread-safe allocator.
		context.allocator = runtime.heap_allocator()
		t := thread.create_and_start_with_data(d, image_decode_worker, runtime.default_context(), self_cleanup = true)
		if t == nil {
			sync.mutex_lock(&d.mu)
			d.workers -= 1
			d.refs -= 1
			started := d.workers
			sync.mutex_unlock(&d.mu)
			return started > 0
		}
	}
	return true
}

// image_load_processed loads a #343 source into the cache: decoded now,
// or pending with its placeholder while a worker decodes it.
@(private = "package")
image_load_processed :: proc(h: ^Host, src: Image_Source) -> Cached_Image {
	a := runtime.heap_allocator()
	item: Cached_Image
	if src.async {
		d := image_decoder_get(h)
		if d != nil {
			bytes, berr := make([]u8, len(src.bytes), a)
			placeholder, perr := make([]u8, 4, a)
			if berr == nil && perr == nil {
				copy(bytes, src.bytes)
				job_src := src
				job_src.bytes = bytes
				h.image_async.next_token += 1
				token := h.image_async.next_token
				if image_decoder_enqueue(d, {src = job_src, token = token}) {
					c := src.placeholder
					placeholder[0], placeholder[1], placeholder[2], placeholder[3] = c.r, c.g, c.b, c.a
					item = {
						id = src.id, width = 1, height = 1, pixels = placeholder, scale = 1,
						pending = true, heap = true, token = token, bytes = i64(len(bytes)) + 4,
						has_alpha_below_255 = c.a < 255, has_alpha_above_0 = c.a > 0,
					}
				} else {
					delete(bytes, a)
					delete(placeholder, a)
				}
			} else {
				delete(bytes, a)
				delete(placeholder, a)
			}
		}
	}
	if !item.pending {
		// Synchronous, or the worker could not take the job.
		dec, ok := image_decode_processed(src)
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
	image_cache_enforce_cap(h)
	return item
}

// image_item_from_decoded turns a decode into a cache entry, taking its
// buffers. A nearest raster image gets a texture for the Stretch and Fit path.
@(private = "package")
image_item_from_decoded :: proc(h: ^Host, id: u64, smooth: bool, dec: ^Decoded_Image) -> Cached_Image {
	if dec.svg != nil {
		item := Cached_Image{
			id = id, width = dec.width, height = dec.height, scale = dec.scale,
			pixels = dec.pixels, mip_levels = 1, heap = true,
			has_alpha_below_255 = dec.below_255, has_alpha_above_0 = dec.above_0,
			bytes = i64(len(dec.pixels)) + i64(len(dec.svg.source)),
			svg = dec.svg,
		}
		dec^ = {}
		return item
	}
	if len(dec.frames) > 0 {
		anim := image_anim_create(dec.frames, dec.loop_count)
		if anim == nil {
			decoded_image_free(dec)
			return {}
		}
		item := Cached_Image{
			id = id, width = dec.width, height = dec.height, scale = dec.scale,
			pixels = anim.frames[0].pixels, mips = anim.frames[0].mips,
			mip_levels = max(anim.frames[0].mip_levels, 1),
			smooth = smooth, heap = true,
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
		smooth = smooth, heap = true,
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

// image_async_drain moves finished decodes into the cache. It runs on the
// host thread at the start of each rebuild, so on_image and the builder
// that follows see the new state. Without a decoder it does nothing.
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
	a := runtime.heap_allocator()
	results := d.done
	d.done = make([dynamic]Image_Decode_Result, a)
	sync.mutex_unlock(&d.mu)
	defer delete(results)
	for &res in results {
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
			// Removed from App.images, or evicted, while it decoded; the
			// prune after this rebuild drops a pending entry.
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
		cached_image_free(old)
		old^ = item
		if item.anim != nil {
			h.image_async.anim_count += 1
		}
		changed = true
		if h.app.on_image != nil {
			h.app.on_image(h.app.user_data, res.id, item.width, item.height, ok)
		}
	}
	if changed {
		image_cache_enforce_cap(h)
	}
	return changed
}

// image_async_busy reports decodes queued, running or not yet drained.
@(private = "package")
image_async_busy :: proc(h: ^Host) -> bool {
	d := h.image_async.decoder
	if d == nil {
		return false
	}
	sync.mutex_lock(&d.mu)
	defer sync.mutex_unlock(&d.mu)
	return len(d.jobs) > 0 || d.busy > 0 || len(d.done) > 0
}

// image_async_wait waits up to timeout for every queued decode to finish.
@(private = "package")
image_async_wait :: proc(h: ^Host, timeout: time.Duration) -> bool {
	d := h.image_async.decoder
	if d == nil {
		return true
	}
	deadline := time.tick_now()
	for {
		sync.mutex_lock(&d.mu)
		idle := len(d.jobs) == 0 && d.busy == 0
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
// asks for its images, wait for their decodes, and rebuild with them,
// until nothing is pending. Apps with no async image do nothing here.
@(private = "package")
image_async_settle :: proc(h: ^Host) -> bool {
	any_async := false
	for src in h.app.images {
		if src.async && len(src.bytes) != 0 {
			any_async = true
			break
		}
	}
	if !any_async {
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

// image_async_destroy lets go of the decoder. Running workers finish the
// image in hand, drop it, and exit; the last one frees the decoder.
@(private = "package")
image_async_destroy :: proc(h: ^Host) {
	d := h.image_async.decoder
	if d == nil {
		return
	}
	h.image_async.decoder = nil
	sync.mutex_lock(&d.mu)
	d.closed = true
	for &job in d.jobs { image_job_free(&job) }
	clear(&d.jobs)
	for &res in d.done { decoded_image_free(&res.dec) }
	clear(&d.done)
	last := image_decoder_release_locked(d)
	sync.cond_broadcast(&d.cond)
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

// image_cache_enforce_cap drops least recently drawn entries while the
// cache is over its cap. Entries drawn in the latest frame and pending
// entries stay.
@(private = "package")
image_cache_enforce_cap :: proc(h: ^Host) {
	cap := image_cache_max_bytes(h)
	if cap < 0 {
		return
	}
	total: i64 = 0
	for item in h.image_cache {
		total += item.bytes
	}
	for total > cap {
		victim := -1
		oldest := max(u64)
		for item, i in h.image_cache {
			if item.pending || item.last_use >= h.image_async.draw_tick {
				continue
			}
			if victim < 0 || item.last_use < oldest {
				victim = i
				oldest = item.last_use
			}
		}
		if victim < 0 {
			return
		}
		total -= h.image_cache[victim].bytes
		if h.image_cache[victim].anim != nil && h.image_async.anim_count > 0 {
			h.image_async.anim_count -= 1
		}
		cached_image_free(&h.image_cache[victim])
		unordered_remove(&h.image_cache, victim)
	}
}

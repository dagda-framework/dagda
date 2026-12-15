package sdlhost

import "base:runtime"
import "core:c"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Host-clock image animation playback (#344): animated WebP, animated GIF and
// APNG share this single frame scheduler.
//
// Invariants:
// - Apps without animated images keep h.image_async.anim_count == 0 and exit
//   every hook on a single integer check (zero per-frame work).
// - Animation runs on host_clock_now(h): wall time in normal runs, virtual
//   time in --clock driven / --driven-clock runs.
// - Frame delays match browser clamping across all three formats: delays
//   <= 10 ms normalize to 100 ms, and delays in 11..15 ms clamp to 16 ms so
//   hostile short delays never pin a core.
// - Offscreen images (not painted with a non-empty clip in the latest frame,
//   or while the window is hidden/minimized) pause and preserve their frame
//   and phase until visible again.
// - Reduced motion (host_reduced_motion(h)) pauses animation and shows frame 0.
// - Idle wakeups (image_anim_wait_ms) never wake the host faster than the
//   soonest visible animation's next frame deadline.

IMAGE_ANIM_DEFAULT_DELAY_MS :: u32(100)
IMAGE_ANIM_SHORT_DELAY_THRESHOLD_MS :: u32(10)
IMAGE_ANIM_MIN_DELAY_MS :: u32(16)
IMAGE_ANIM_MAX_FRAMES :: 4096
IMAGE_ANIM_MAX_DECODE_BYTES :: i64(256 * 1024 * 1024)

@(private = "package")
Image_Anim_Frame :: struct {
	pixels:     []u8, // straight-alpha RGBA8
	mips:       []u8, // mip levels 1.. (when smooth)
	mip_levels: int,
	delay_ms:   u32,
	below_255:  bool,
	above_0:    bool,
}

@(private = "package")
Image_Anim :: struct {
	frames:            []Image_Anim_Frame,
	loop_count:        u32, // 0 = infinite, N > 0 = total play count
	cycle_ms:          u64, // sum of frame delays in one cycle
	frame_index:       int,
	loops_done:        u32,
	finished:          bool,
	accum_ms:          u64,
	last_step_ms:      u64,
	clock_synced:      bool,
	last_visible_tick: u64,
	was_visible:       bool,
	allocator:         runtime.Allocator,
}

// image_anim_normalize_delay clamps frame delays like browsers across WebP,
// GIF, and APNG: delays <= 10 ms become 100 ms, and delays < 16 ms clamp to
// 16 ms so animations never spin at ~1000 fps.
@(private = "package")
image_anim_normalize_delay :: proc(ms: u32) -> u32 {
	if ms <= IMAGE_ANIM_SHORT_DELAY_THRESHOLD_MS {
		return IMAGE_ANIM_DEFAULT_DELAY_MS
	}
	if ms < IMAGE_ANIM_MIN_DELAY_MS {
		return IMAGE_ANIM_MIN_DELAY_MS
	}
	return ms
}

@(private = "package")
image_anim_frames_free :: proc(frames: []Image_Anim_Frame, allocator := context.allocator) {
	if len(frames) == 0 {
		return
	}
	a := allocator.procedure != nil ? allocator : context.allocator
	for &f in frames {
		delete(f.pixels, a)
		delete(f.mips, a)
	}
	delete(frames, a)
}

@(private = "package")
image_anim_free :: proc(anim: ^Image_Anim) {
	if anim == nil {
		return
	}
	a := anim.allocator.procedure != nil ? anim.allocator : context.allocator
	image_anim_frames_free(anim.frames, a)
	free(anim, a)
}

@(private = "package")
image_anim_create :: proc(frames: []Image_Anim_Frame, loop_count: u32, allocator := context.allocator) -> ^Image_Anim {
	if len(frames) <= 1 {
		return nil
	}
	a := allocator.procedure != nil ? allocator : context.allocator
	anim, err := new(Image_Anim, a)
	if err != nil {
		return nil
	}
	cycle: u64 = 0
	for &f in frames {
		f.delay_ms = image_anim_normalize_delay(f.delay_ms)
		cycle += u64(f.delay_ms)
	}
	anim.frames = frames
	anim.loop_count = loop_count
	anim.cycle_ms = max(cycle, 1)
	anim.allocator = a
	return anim
}

@(private = "package")
image_anim_bytes :: proc(anim: ^Image_Anim) -> i64 {
	if anim == nil {
		return 0
	}
	total: i64 = 0
	for f in anim.frames {
		total += i64(len(f.pixels)) + i64(len(f.mips))
	}
	return total
}

@(private = "package")
image_anim_bind_frame :: proc(item: ^Cached_Image, idx: int, renderer: ^sdl.Renderer) {
	if item == nil || item.anim == nil || idx < 0 || idx >= len(item.anim.frames) {
		return
	}
	item.anim.frame_index = idx
	// Invalidate dirty-region tiles that show this image (#363).
	item.frame_revision += 1
	f := &item.anim.frames[idx]
	item.pixels = f.pixels
	item.mips = f.mips
	item.mip_levels = max(f.mip_levels, 1)
	item.has_alpha_below_255 = f.below_255
	item.has_alpha_above_0 = f.above_0
	if !item.smooth && item.texture != nil && renderer != nil && len(f.pixels) >= item.width * item.height * 4 {
		_ = sdl.UpdateTexture(item.texture, nil, raw_data(f.pixels), c.int(4 * item.width))
	}
}

@(private = "package")
image_anim_rect_visible :: proc(h: ^Host, bounds: sdl.FRect, sx, sy, angle: f32) -> bool {
	if h == nil || h.renderer == nil || !(bounds.w > 0 && bounds.h > 0) {
		return false
	}
	if h.tray.window_hidden {
		return false
	}
	if h.window != nil && (.MINIMIZED in sdl.GetWindowFlags(h.window)) {
		return false
	}
	vis_box := bounds
	if angle != 0 {
		aabb := dagda.rotated_aabb({bounds.x, bounds.y, bounds.w, bounds.h}, angle)
		vis_box = {aabb.x, aabb.y, aabb.width, aabb.height}
	}
	eff_sx := sx > 0 ? sx : 1
	eff_sy := sy > 0 ? sy : 1
	clip := intersect_sdl_rect(
		canvas_clip_rect(vis_box),
		canvas_clip_rect({0, 0, h.viewport.width * eff_sx, h.viewport.height * eff_sy}),
	)
	if sdl.RenderClipEnabled(h.renderer) {
		prev: sdl.Rect
		sdl.GetRenderClipRect(h.renderer, &prev)
		clip = intersect_sdl_rect(clip, prev)
	}
	return clip.w > 0 && clip.h > 0
}

// image_anim_mark_visible records that an animated image was painted on-screen
// during the current frame, synchronizing its clock on initial appearance or
// resume from offscreen pause, and enforcing reduced motion (frame 0).
@(private = "package")
image_anim_mark_visible :: proc(h: ^Host, id: u64, bounds: sdl.FRect, sx, sy, angle: f32) -> bool {
	if h == nil || h.image_async.anim_count == 0 {
		return false
	}
	if !image_anim_rect_visible(h, bounds, sx, sy, angle) {
		return false
	}
	for &item in h.image_cache {
		if item.id != id || item.anim == nil {
			continue
		}
		anim := item.anim
		anim.last_visible_tick = h.image_async.draw_tick
		now := host_clock_now(h)
		if !anim.clock_synced || !anim.was_visible {
			anim.last_step_ms = now
			anim.clock_synced = true
			anim.was_visible = true
		}
		if host_reduced_motion(h) && anim.frame_index != 0 {
			anim.accum_ms = 0
			anim.loops_done = 0
			anim.finished = false
			image_anim_bind_frame(&item, 0, h.renderer)
		}
		return true
	}
	return false
}

@(private = "file")
image_anim_is_visible :: proc(h: ^Host, anim: ^Image_Anim) -> bool {
	if h == nil || anim == nil || h.image_async.draw_tick == 0 {
		return false
	}
	if h.tray.window_hidden {
		return false
	}
	if h.window != nil && (.MINIMIZED in sdl.GetWindowFlags(h.window)) {
		return false
	}
	return anim.last_visible_tick == h.image_async.draw_tick
}

// image_anim_step_one advances anim by elapsed milliseconds, returning true
// when the displayed frame index changed.
@(private = "package")
image_anim_step_one :: proc(anim: ^Image_Anim, elapsed: u64) -> bool {
	if anim == nil || anim.finished || len(anim.frames) <= 1 || elapsed == 0 {
		return false
	}
	prev := anim.frame_index
	rem := anim.accum_ms + elapsed

	if anim.cycle_ms > 0 && rem >= anim.cycle_ms {
		if anim.loop_count == 0 {
			rem %= anim.cycle_ms
		} else {
			full_cycles := rem / anim.cycle_ms
			left := u64(anim.loop_count - anim.loops_done)
			if full_cycles >= left {
				anim.loops_done = anim.loop_count
				anim.finished = true
				anim.frame_index = len(anim.frames) - 1
				anim.accum_ms = 0
				return anim.frame_index != prev
			}
			anim.loops_done += u32(full_cycles)
			rem -= full_cycles * anim.cycle_ms
		}
	}

	for !anim.finished {
		d := u64(max(anim.frames[anim.frame_index].delay_ms, IMAGE_ANIM_MIN_DELAY_MS))
		if rem < d {
			break
		}
		rem -= d
		next := anim.frame_index + 1
		if next >= len(anim.frames) {
			if anim.loop_count > 0 {
				anim.loops_done += 1
				if anim.loops_done >= anim.loop_count {
					anim.finished = true
					anim.frame_index = len(anim.frames) - 1
					rem = 0
					break
				}
			}
			next = 0
		}
		anim.frame_index = next
	}
	anim.accum_ms = rem
	return anim.frame_index != prev
}

// image_anim_tick updates all cached animated images to host clock time now.
// Returns true when any displayed frame changed (caller sets needs_redraw).
// Zero-cost fast path when no animated images are cached.
@(private = "package")
image_anim_tick :: proc(h: ^Host, now: u64) -> (changed: bool) {
	if h == nil || h.image_async.anim_count == 0 {
		return false
	}
	reduced := host_reduced_motion(h)
	for &item in h.image_cache {
		anim := item.anim
		if anim == nil || len(anim.frames) <= 1 {
			continue
		}
		if reduced {
			anim.last_step_ms = now
			anim.clock_synced = true
			if anim.frame_index != 0 || anim.accum_ms != 0 || anim.loops_done != 0 || anim.finished {
				prev := anim.frame_index
				anim.accum_ms = 0
				anim.loops_done = 0
				anim.finished = false
				if prev != 0 {
					image_anim_bind_frame(&item, 0, h.renderer)
					changed = true
				}
			}
			continue
		}
		if !image_anim_is_visible(h, anim) {
			anim.was_visible = false
			anim.last_step_ms = now
			continue
		}
		if !anim.clock_synced || !anim.was_visible {
			anim.clock_synced = true
			anim.was_visible = true
			anim.last_step_ms = now
			continue
		}
		if anim.finished {
			anim.last_step_ms = now
			continue
		}
		elapsed := now >= anim.last_step_ms ? now - anim.last_step_ms : 0
		anim.last_step_ms = now
		if elapsed > 0 && image_anim_step_one(anim, elapsed) {
			image_anim_bind_frame(&item, anim.frame_index, h.renderer)
			changed = true
		}
	}
	return changed
}

// image_anim_apply_reduced_motion snaps any active animated images back to
// frame 0 when reduced motion turns on.
@(private = "package")
image_anim_apply_reduced_motion :: proc(h: ^Host) {
	if h == nil || h.image_async.anim_count == 0 {
		return
	}
	if image_anim_tick(h, host_clock_now(h)) {
		h.needs_redraw = true
	}
}

// image_anim_next_due_ms reports the earliest host-clock timestamp at which a
// visible animated image changes frame. When include_repeating is false (used
// by clock settle), infinite-loop animations are excluded so settle terminates.
@(private = "package")
image_anim_next_due_ms :: proc(h: ^Host, now: u64, include_repeating: bool) -> (due_ms: u64, ok: bool) {
	if h == nil || h.image_async.anim_count == 0 || host_reduced_motion(h) {
		return 0, false
	}
	best: u64 = 0
	found := false
	for item in h.image_cache {
		anim := item.anim
		if anim == nil || len(anim.frames) <= 1 || anim.finished {
			continue
		}
		if !include_repeating && anim.loop_count == 0 {
			continue
		}
		if !image_anim_is_visible(h, anim) || !anim.clock_synced {
			continue
		}
		d := u64(max(anim.frames[anim.frame_index].delay_ms, IMAGE_ANIM_MIN_DELAY_MS))
		rem := d > anim.accum_ms ? d - anim.accum_ms : 0
		due := rem > max(u64) - anim.last_step_ms ? max(u64) : anim.last_step_ms + rem
		if !found || due < best {
			best = due
			found = true
		}
	}
	if !found {
		return 0, false
	}
	_ = now
	return best, true
}

// image_anim_wait_ms bounds SDL_WaitEventTimeout for the soonest visible
// animated image frame change in wall-time mode. Never shortens wait_ms when
// no animated images are active, when offscreen, or under reduced motion.
@(private = "package")
image_anim_wait_ms :: proc(h: ^Host, now: u64, wait_ms: c.int) -> c.int {
	if h == nil || h.clock.driven || h.image_async.anim_count == 0 {
		return wait_ms
	}
	due, ok := image_anim_next_due_ms(h, now, true)
	if !ok {
		return wait_ms
	}
	if due <= now {
		return 0
	}
	rem := due - now
	if rem < u64(wait_ms) {
		return c.int(rem)
	}
	return wait_ms
}

// image_anim_advance_virtual advances visible animated images by ms for
// headless --virtual-time captures. Skips drawing when the app has no
// potentially animated image formats.
@(private = "package")
image_anim_advance_virtual :: proc(h: ^Host, ms: f32) {
	if h == nil || !(ms > 0) || math.is_nan(ms) || math.is_inf(ms) || host_reduced_motion(h) {
		return
	}
	// Ensure first-frame animated images are loaded and marked visible before
	// advancing, without adding an extra draw for apps with only static images.
	if h.image_async.anim_count == 0 && h.image_async.draw_tick == 0 {
		has_anim_candidate := false
		for src in h.app.images {
			if len(src.bytes) == 0 {
				continue
			}
			#partial switch src.format {
			case .WebP, .GIF, .APNG:
				has_anim_candidate = true
			}
			if has_anim_candidate {
				break
			}
		}
		if has_anim_candidate {
			host_draw(h)
		}
	}
	if h.image_async.anim_count == 0 {
		return
	}
	dt := u64(math.round(ms))
	if dt == 0 {
		return
	}
	for &item in h.image_cache {
		anim := item.anim
		if anim == nil || len(anim.frames) <= 1 || !image_anim_is_visible(h, anim) {
			continue
		}
		if image_anim_step_one(anim, dt) {
			image_anim_bind_frame(&item, anim.frame_index, h.renderer)
		}
	}
}

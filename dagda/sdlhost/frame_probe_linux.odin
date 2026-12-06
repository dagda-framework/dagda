package sdlhost

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import sdl "vendor:sdl3"

when FRAME_PROBE {
	// One armed event and one set of counters on this host thread. Streaming
	// a completed sample happens after the timestamp. No retained event log.
	@(private="package")
	Probe_Cause :: enum { None, Startup, Key, Text, Motion, Press, Release, Blink, Resize }

	@(thread_local, private="package")
	probe: struct {
		armed, active: Probe_Cause,
		saved_blink: Caret_Blink,
		blink_due: u64,
		input, dispatch, builder_ns, resolve_ns, draw_start, submit_start, cpu_start: u64,
		element_start, element_ns, id1_start, id1_ns: u64,
		builds, resolved, widths, styled_layouts, plain_labels, painted, visited: int,
	}

	@(thread_local, private="package")
	probe_work: struct {
		builds, frames, start_builds, start_frames: u64,
		checkpoint_pending: bool,
	}

	@(private="package")
	probe_checkpoint :: proc() {
		if !probe_work.checkpoint_pending { return }
		fmt.printf("CHECKPOINT builds_after_drain=%d frames_after_drain=%d\n",
			probe_work.builds-probe_work.start_builds, probe_work.frames-probe_work.start_frames)
		_ = os.flush(os.stdout)
		probe_work.checkpoint_pending = false
	}

	@(private="package")
	probe_begin :: proc(cause: Probe_Cause, input: u64) {
		if probe.armed != cause { return }
		now := sdl.GetTicksNS()
		probe_work.start_builds, probe_work.start_frames = probe_work.builds, probe_work.frames
		probe = {active=cause, saved_blink=probe.saved_blink, input=input > 0 ? input : now, dispatch=now}
	}

	@(private="package")
	probe_input :: proc(ev: ^sdl.Event) {
		#partial switch ev.type {
		case .KEY_DOWN: probe_begin(.Key, ev.common.timestamp)
		case .TEXT_INPUT: probe_begin(.Text, ev.common.timestamp)
		case .MOUSE_BUTTON_DOWN: probe_begin(.Press, ev.common.timestamp)
		case .MOUSE_BUTTON_UP: probe_begin(.Release, ev.common.timestamp)
		case .MOUSE_MOTION: probe_begin(.Motion, ev.common.timestamp)
		case .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED: probe_begin(.Resize, ev.common.timestamp)
		}
	}

	@(private="package")
	probe_cpu_ns :: proc() -> u64 {
		ts, err := linux.clock_gettime(.THREAD_CPUTIME_ID)
		assert(err == .NONE)
		return u64(ts.time_sec)*1_000_000_000 + u64(ts.time_nsec)
	}

	@(private="package")
	probe_control :: proc(h: ^Host, line: string) -> bool {
		if line == "frame-checkpoint" {
			// Reply at the end of this event-loop iteration, after any redraw
			// requested by the already queued events has been submitted.
			probe_work.checkpoint_pending = true
			return true
		}
		if strings.has_prefix(line, "frame-size ") {
			w, ht, ok := parse_size_arg(line[len("frame-size "):])
			if ok && probe.armed == .Resize && sdl.SetWindowSize(h.window, w, ht) {
				fmt.println("CONTROL_OK frame-size")
			} else {
				fmt.println("CONTROL_ERR frame-size")
			}
			_ = os.flush(os.stdout)
			return true
		}
		if !strings.has_prefix(line, "frame-probe ") { return false }
		cause: Probe_Cause
		switch line[len("frame-probe "):] {
		case "key": cause = .Key
		case "text": cause = .Text
		case "motion": cause = .Motion
		case "press": cause = .Press
		case "release": cause = .Release
		case "resize": cause = .Resize
		case "blink": cause = .Blink
		}
		if cause == .None || probe.armed != .None || probe.active != .None {
			fmt.println("CONTROL_ERR invalid or outstanding frame probe")
		} else {
			probe.armed = cause
			if cause == .Blink {
				// Headless drivers may never focus a window or have a system
				// blink interval. Schedule a real event-loop phase transition.
				probe.saved_blink = h.caret_blink
				h.caret_blink = {on_ms=10, off_ms=10, reset_ms=sdl.GetTicks()}
				probe.blink_due = (h.caret_blink.reset_ms + 10)*1_000_000
			}
			fmt.println("CONTROL_OK frame-probe")
		}
		_ = os.flush(os.stdout)
		return true
	}

	@(private="package")
	probe_finish :: proc(h: ^Host, ok: bool) {
		end := sdl.GetTicksNS()
		cpu := probe_cpu_ns() - probe.cpu_start
		sx, sy := host_render_scale(h)
		fmt.printf("FRAME cause=%v ok=%t input_ns=%d queue_ns=%d builder_ns=%d resolve_ns=%d draw_ns=%d elements_ns=%d id1_ns=%d submit_ns=%d submit_cpu_ns=%d builds=%d resolved=%d styled_layouts=%d plain_labels=%d width_measures=%d frames=%d visited=%d caret=%d hidden=%t focused=%t viewport_w=%.0f backend=%s renderer=%s scale_x=%.3f scale_y=%.3f\n",
			probe.active, ok, end-probe.input, probe.dispatch-probe.input, probe.builder_ns, probe.resolve_ns,
			probe.submit_start-probe.draw_start, probe.element_ns, probe.id1_ns, end-probe.submit_start, cpu,
			probe.builds, probe.resolved, probe.styled_layouts, probe.plain_labels, probe.widths,
			probe.painted, probe.visited, h.text_edit.session.caret, h.caret_blink.hidden, h.text_edit.focused,
			h.viewport.width, sdl.GetCurrentVideoDriver(), sdl.GetRendererName(h.renderer), sx, sy)
		_ = os.flush(os.stdout)
		if probe.active == .Blink { h.caret_blink = probe.saved_blink }
		probe = {}
	}
}

package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

ROW_H :: 32
WIDTH :: 360

Outline :: struct {
    titles: []string,              // indexed by permanent ID
    order: []dagda.Object_Id,      // reorderable document order
    rows: [dynamic]dagda.Canvas_Element,
    height, scroll_y: int,
    windowed: bool,
    selected: dagda.Object_Id,
}

init_outline :: proc(o: ^Outline, count: int, windowed: bool) {
    o^ = {height = 384, windowed = windowed, titles = make([]string, count), order = make([]dagda.Object_Id, count)}
    for i in 0..<count {
        o.order[i] = dagda.Object_Id(i)
        o.titles[i] = fmt.aprintf("Slide %d", i+1)
    }
}

destroy_outline :: proc(o: ^Outline) {
    for title in o.titles { delete(title) }
    delete(o.titles)
    delete(o.order)
    delete(o.rows)
}

visible_range :: proc(o: ^Outline) -> (first, end: int) {
    return o.scroll_y / ROW_H, min((o.scroll_y + o.height + ROW_H - 1)/ROW_H, len(o.order))
}

build_rows :: proc(data: rawptr) -> dagda.Canvas {
    o := (^Outline)(data)
    o.scroll_y = clamp(o.scroll_y, 0, max(len(o.order)*ROW_H-o.height, 0))
    first, end := 0, len(o.order)
    if o.windowed { first, end = visible_range(o) }
    clear(&o.rows)
    for i in first..<end {
        id := o.order[i]
        append(&o.rows, dagda.Canvas_Element{
            info = {id=id, role="outline.row"}, kind=.Button, text=o.titles[id],
            bounds={x=0, y=f32(i*ROW_H-o.scroll_y), width=WIDTH, height=ROW_H},
        })
    }
    return {size={width=WIDTH,height=f32(o.height)}, elements=o.rows[:]}
}

// Explicit document navigation. The selected document row can outlive its
// materialized button. Resolve its position from stable identity after reorder.
navigate :: proc(data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
    o := (^Outline)(data)
    index := 0
    for id, i in o.order { if id == o.selected { index=i; break } }
    #partial switch key {
    case .PageDown: index += max(o.height / ROW_H, 1)
    case .PageUp:   index -= max(o.height / ROW_H, 1)
    case .Home:     index = 0
    case .End:      index = len(o.order)-1
    case: return false
    }
    index = clamp(index, 0, len(o.order)-1)
    o.selected = o.order[index]
    o.scroll_y = clamp(o.scroll_y, (index+1)*ROW_H-o.height, index*ROW_H)
    return true
}

activate :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
    if action != .Activate { return false }
    o := (^Outline)(data)
    o.selected = id
    return true
}

main :: proc() {
    if len(os.args) != 4 { fmt.eprintln("usage: outline eager|windowed ROWS SAMPLES"); os.exit(2) }
    mode := os.args[1]
    count, ok_count := strconv.parse_int(os.args[2])
    samples, ok_samples := strconv.parse_int(os.args[3])
    if (mode != "eager" && mode != "windowed") || !ok_count || !ok_samples || count < 2 || samples < 1 {
        os.exit(2)
    }
    if !sdl.Init({.VIDEO}) { panic(string(sdl.GetError())) }
    defer sdl.Quit()

    tracker: mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker, context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator = mem.tracking_allocator(&tracker)
    o: Outline
    init_outline(&o,count,mode=="windowed")
    defer destroy_outline(&o)
    h := sdlhost.Host{app={canvas=build_rows,user_data=&o,on_key=navigate,handle=activate}}
    if !sdl.CreateWindowAndRenderer("Outline", WIDTH, i32(o.height), {.HIDDEN}, &h.window, &h.renderer) { panic(string(sdl.GetError())) }
    defer sdl.DestroyWindow(h.window)
    defer sdl.DestroyRenderer(h.renderer)
    if !sdlhost.font_init(&h.font) { panic("font unavailable") }
    defer sdlhost.font_destroy(&h.font)
    defer dagda.frame_destroy(&h.frame)
    defer dagda.frame_destroy(&h.driver_frame)
    h.viewport = {width=WIDTH, height=f32(o.height)}
    if !sdlhost.host_rebuild_frame(&h) || !sdlhost.host_render(&h) { panic("initial frame failed") }

    fmt.println("mode,rows,operation,sample,frame_ns,rows_built,rows_submitted,rows_visible,allocs,alloc_bytes,live_bytes")
    for i in -5..<samples {
        for op in ([?]string{"scroll", "resize", "reorder"}) {
            allocs, allocated := tracker.total_allocation_count, tracker.total_memory_allocated
            start := time.tick_now()
            switch op {
            case "scroll":
                // A half-row offset exercises clipping at both viewport edges.
                o.scroll_y = (((i+5)*17) % count)*ROW_H + ROW_H/2
            case "resize":
                o.height = o.height == 384 ? 480 : 384
                if !sdl.SetWindowSize(h.window,WIDTH,i32(o.height)) { panic(string(sdl.GetError())) }
                h.viewport.height = f32(o.height)
            case "reorder":
                a := min(o.scroll_y / ROW_H,count-2)
                o.order[a],o.order[a+1] = o.order[a+1],o.order[a]
            }
            if !sdlhost.host_rebuild_frame(&h) || !sdlhost.host_render(&h) { panic("frame failed") }
            elapsed := time.tick_since(start)
            first, end := visible_range(&o)
            if i >= 0 {
                fmt.printf("%s,%d,%s,%d,%d,%d,%d,%d,%d,%d,%d\n", mode,count,op,i,i64(elapsed),
                    len(o.rows),len(h.frame.elements),end-first,tracker.total_allocation_count-allocs,
                    tracker.total_memory_allocated-allocated,tracker.current_memory_allocated)
            }
        }
    }
}

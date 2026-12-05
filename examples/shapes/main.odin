package main

import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

State :: struct {
	elements: [4]dagda.Canvas_Element,
	graphics: [4]sdlhost.Graphic,
	zones: [4]sdlhost.Edge_Zone,
	press: dagda.Point,
	before: dagda.Rect,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	return {size={320,240}, elements=s.elements[:]}
}

pointer :: proc(data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	if !ev.has_target || ev.target_id < 1 || ev.target_id > 4 { return false }
	s := (^State)(data)
	rect := &s.elements[int(ev.target_id)-1].bounds
	switch ev.phase {
	case .Press:
		s.before, s.press = rect^, ev.point
		return false
	case .Cancel:
		rect^ = s.before
	case .Move, .Release:
		dx, dy := ev.point.x-s.press.x, ev.point.y-s.press.y
		b := s.before
		left, right := b.x, b.x+b.width
		top, bottom := b.y, b.y+b.height
		#partial switch ev.region {
		case .NW, .W, .SW: left = min(left+dx, right-24)
		case .NE, .E, .SE: right = max(right+dx, left+24)
		}
		#partial switch ev.region {
		case .NW, .N, .NE: top = min(top+dy, bottom-24)
		case .SW, .S, .SE: bottom = max(bottom+dy, top+24)
		}
		rect^ = {left, top, right-left, bottom-top}
		if ev.region == .Interior || ev.region == .Border {
			rect.x += dx; rect.y += dy
		}
	}
	return true
}

cursor :: proc(_: rawptr, ev: sdlhost.Hover_Event) -> sdlhost.Pointer_Shape {
	if !ev.has_target { return .Auto }
	switch ev.region {
	case .Border, .Interior: return .Move
	case .NW, .SE: return .Resize_NW_SE
	case .SW, .NE: return .Resize_NE_SW
	case .W, .E: return .Resize_EW
	case .N, .S: return .Resize_NS
	}
	return .Auto
}

toggle_fit :: proc(data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	if key != .Space || mods != {} || repeat { return false }
	g := &(^State)(data).graphics[3]
	g.image_fit = g.image_fit == .Fit ? .Stretch : .Fit
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	s := State{
		elements = {
			{info={1,"rectangle"}, kind=.Rectangle, bounds={20,20,100,60}},
			{info={2,"ellipse"}, kind=.Ellipse, bounds={160,20,120,60}},
			{info={3,"line"}, kind=.Line, bounds={20,120,100,80}},
			{info={4,"image"}, kind=.Image, bounds={160,120,120,80}},
		},
		graphics = {
			{id=1, fill={10,120,200,255}, stroke={255,190,0,255}, stroke_width=4, corner_radius=12},
			{id=2, fill={30,180,100,255}, stroke={240,80,90,255}, stroke_width=4},
			{id=3, start={0.1,0.875}, end={0.9,0.125}, stroke={230,235,245,255}, stroke_width=4},
			{id=4, image_id=42, image_fit=.Fit},
		},
	}
	for &zone, i in s.zones { zone = {id=s.elements[i].info.id, band=5, handle_size=8} }
	assets := [?]sdlhost.Image_Source{{id=42, format=.PNG, bytes=#load("tile.png", []u8)}}
	os.exit(sdlhost.run({
		title="Shapes", width=320, height=240, user_data=&s, canvas=canvas,
		graphics=s.graphics[:], images=assets[:], edge_zones=s.zones[:],
		on_pointer=pointer, pointer_shape=cursor, on_key=toggle_fit,
	}, opts))
}

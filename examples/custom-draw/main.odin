package main

import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

Chart :: struct {
	elements: [1]dagda.Canvas_Element,
	drawings: [1]sdlhost.Custom_Drawing,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^Chart)(data)
	return {size={240,160}, elements=s.elements[:]}
}

paint :: proc(data: rawptr, _: dagda.Object_Id, ctx: ^sdlhost.Draw_Context) {
	s := (^Chart)(data)
	sdlhost.draw_fill_rect(ctx, {-10,-10,220,140}, {24,40,58,255})
	sdlhost.draw_string(ctx, {12,8}, "Samples", 16, {236,243,246,255})
	for height, i in ([5]f32{28,52,36,68,44}) {
		h := s.drawings[0].revision % 2 == 0 ? height : 84-height
		sdlhost.draw_fill_rect(ctx, {16+36*f32(i),104-h,20,h}, {70,201,166,255})
	}
	sdlhost.draw_segment(ctx, {10,105}, {190,105}, 2, {192,206,213,255})
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^Chart)(data)
	if id != s.elements[0].info.id || action != .Activate { return false }
	s.drawings[0].revision += 1
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	s := Chart{
		elements={{info={17,"chart.samples"}, kind=.Custom, text="Samples", bounds={20,20,200,120}}},
		drawings={{id=17, corner_radius=16, paint=paint}},
	}
	os.exit(sdlhost.run({title="Samples", width=240, height=160, user_data=&s,
		canvas=canvas, handle=handle, custom_drawings=s.drawings[:]}, opts))
}

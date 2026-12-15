#+test
package driver

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "dagda:dagda"

@(test)
test_inspect_omits_links_and_inline_images_when_absent :: proc(t: ^testing.T) {
	els := [1]dagda.Element{{info = {id = 1, role = "msg.plain"}, kind = .Label, text = "Plain text"}}
	frame, ok := dagda.resolve({elements = els[:]}, {400, 100})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	reply, _ := dispatch(frame, nil, nil, `{"op":"inspect"}`)
	defer delete(reply)
	testing.expect(t, !strings.contains(reply, `"links"`))
	testing.expect(t, !strings.contains(reply, `"inline_images"`))
}

@(test)
test_inspect_and_invoke_text_links_and_inline_images :: proc(t: ^testing.T) {
	text := "See https://dagda.dev and @alice \uFFFC"
	els := [1]dagda.Element{{info = {id = 1, role = "msg.body"}, kind = .Label, text = text}}
	frame, ok := dagda.resolve({elements = els[:]}, {400, 100})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	wrap_rects := [2]dagda.Rect{
		{x = 200, y = 20, width = 80, height = 22},
		{x = 20, y = 42, width = 60, height = 22},
	}
	links := [2]dagda.Resolved_Text_Link{
		{
			spec       = {id = 1, start = 4, end = 21, action_id = 101, role = "msg.link.docs", kind = .Link},
			bounds     = wrap_rects[0],
			has_bounds = true,
			rects      = wrap_rects[:],
		},
		{
			spec       = {id = 1, start = 26, end = 32, action_id = 102, role = "msg.mention.alice", kind = .Entity},
			bounds     = {x = 190, y = 20, width = 56, height = 22},
			has_bounds = true,
		},
	}
	img_start := len(text) - 3
	imgs := [1]dagda.Resolved_Inline_Image{
		{
			spec            = {id = 1, start = img_start, end = len(text), image_id = 500},
			aspect          = 1,
			resolved_width  = 22,
			resolved_height = 22,
			bounds          = {x = 252, y = 20, width = 22, height = 22},
			has_bounds      = true,
		},
	}
	frame.text_links = links[:]
	frame.inline_images = imgs[:]

	// Full inspect includes links and inline_images.
	reply, applied := dispatch(frame, nil, nil, `{"op":"inspect"}`)
	defer delete(reply)
	testing.expect(t, !applied)

	val, err := json.parse_string(reply)
	testing.expect_value(t, err, json.Error.None)
	defer json.destroy_value(val)
	root := val.(json.Object)
	testing.expect(t, root["ok"].(json.Boolean))
	arr := root["elements"].(json.Array)
	testing.expect_value(t, len(arr), 1)
	el_obj := arr[0].(json.Object)

	links_arr := el_obj["links"].(json.Array)
	testing.expect_value(t, len(links_arr), 2)
	l0 := links_arr[0].(json.Object)
	testing.expect_value(t, l0["id"].(json.Float), f64(101))
	testing.expect_value(t, l0["role"].(json.String), "msg.link.docs")
	testing.expect_value(t, l0["kind"].(json.String), "link")
	testing.expect_value(t, l0["text"].(json.String), "https://dagda.dev")
	l0_rects := l0["rects"].(json.Array)
	testing.expect_value(t, len(l0_rects), 2)
	l0_bounds := l0["bounds"].(json.Object)
	testing.expect_value(t, l0_bounds["x"].(json.Float), f64(200))
	l1 := links_arr[1].(json.Object)
	testing.expect_value(t, l1["id"].(json.Float), f64(102))
	testing.expect_value(t, l1["role"].(json.String), "msg.mention.alice")
	testing.expect_value(t, l1["kind"].(json.String), "entity")
	testing.expect_value(t, l1["text"].(json.String), "@alice")
	l1_rects := l1["rects"].(json.Array)
	testing.expect_value(t, len(l1_rects), 1)

	imgs_arr := el_obj["inline_images"].(json.Array)
	testing.expect_value(t, len(imgs_arr), 1)
	im0 := imgs_arr[0].(json.Object)
	testing.expect_value(t, im0["image_id"].(json.Float), f64(500))
	testing.expect_value(t, im0["width"].(json.Float), f64(22))
	testing.expect_value(t, im0["height"].(json.Float), f64(22))

	// Inspect by link role reports the link itself, not the parent element.
	by_role, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"msg.mention.alice"}`)
	defer delete(by_role)
	rv, rerr := json.parse_string(by_role)
	testing.expect_value(t, rerr, json.Error.None)
	defer json.destroy_value(rv)
	rroot := rv.(json.Object)
	testing.expect(t, rroot["ok"].(json.Boolean))
	rarr := rroot["elements"].(json.Array)
	testing.expect_value(t, len(rarr), 1)
	rel := rarr[0].(json.Object)
	testing.expect_value(t, rel["id"].(json.Float), f64(102))
	testing.expect_value(t, rel["role"].(json.String), "msg.mention.alice")
	testing.expect_value(t, rel["kind"].(json.String), "entity")
	testing.expect_value(t, rel["text"].(json.String), "@alice")

	// Invoke reaches the same Action_Handler for both URL and mention.
	Record :: struct {
		last_id: dagda.Object_Id,
		count:   int,
	}
	rec: Record
	handler :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
		r := (^Record)(ud)
		if action == .Activate && (id == 101 || id == 102) {
			r.last_id = id
			r.count += 1
			return true
		}
		return false
	}

	inv1, app1 := dispatch(frame, handler, &rec, `{"op":"invoke","id":101,"action":"activate"}`)
	defer delete(inv1)
	testing.expect(t, app1)
	testing.expect(t, strings.contains(inv1, `"ok":true`))
	testing.expect_value(t, rec.last_id, dagda.Object_Id(101))

	inv2, app2 := dispatch(frame, handler, &rec, `{"op":"invoke","id":102,"action":"activate"}`)
	defer delete(inv2)
	testing.expect(t, app2)
	testing.expect_value(t, rec.last_id, dagda.Object_Id(102))
	testing.expect_value(t, rec.count, 2)
}

@(test)
test_policy_allows_and_denies_link_invoke_by_role :: proc(t: ^testing.T) {
	els := [1]dagda.Element{{info = {id = 1, role = "msg.body"}, kind = .Label, text = "See @alice and @bob"}}
	frame, ok := dagda.resolve({elements = els[:]}, {400, 100})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	links := [3]dagda.Resolved_Text_Link{
		{spec = {id = 1, start = 4, end = 10, action_id = 101, role = "msg.mention.alice", kind = .Entity}},
		{spec = {id = 1, start = 15, end = 19, action_id = 102, role = "msg.mention.bob", kind = .Entity}},
		{spec = {id = 1, start = 0, end = 3, action_id = 103, role = "", kind = .Link}},
	}
	frame.text_links = links[:]

	allowed_roles := [2]string{"msg.mention.alice", "msg.body"}
	srv: Server
	srv.policy = {
		enabled              = true,
		allowed_invoke_roles = allowed_roles[:],
	}
	req1, p1 := parse_request(`{"op":"invoke","id":101,"action":"activate"}`)
	testing.expect(t, p1)
	defer request_destroy(&req1)
	ok1, _ := authorize_request(&srv, frame, {.Invoke}, req1)
	testing.expect(t, ok1)

	// Explicitly roled link not in allowlist is denied even though parent role is allowed.
	req2, p2 := parse_request(`{"op":"invoke","id":102,"action":"activate"}`)
	testing.expect(t, p2)
	defer request_destroy(&req2)
	ok2, code2 := authorize_request(&srv, frame, {.Invoke}, req2)
	testing.expect(t, !ok2)
	testing.expect_value(t, code2, "Permission_Denied")

	// Role-less link falls back to its parent element's role ("msg.body").
	req3, p3 := parse_request(`{"op":"invoke","id":103,"action":"activate"}`)
	testing.expect(t, p3)
	defer request_destroy(&req3)
	ok3, _ := authorize_request(&srv, frame, {.Invoke}, req3)
	testing.expect(t, ok3)

	// Disabled parent exposes links with "disabled":true and empty actions.
	frame.elements[0].disabled = true
	dis_reply, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"msg.mention.alice"}`)
	defer delete(dis_reply)
	testing.expect(t, strings.contains(dis_reply, `"disabled":true`))
	testing.expect(t, strings.contains(dis_reply, `"actions":[]`))
}

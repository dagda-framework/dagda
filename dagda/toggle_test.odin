#+test
#+build !js
package dagda

import "core:testing"

@(test)
test_toggle_state_of :: proc(t: ^testing.T) {
	entries := [?]Toggle_Button{
		{id = 0, state = nil}, // unbound zeroed slot must not shadow a later id=0
		{id = 0, state = .Off},
		{id = 1, state = .On},
		{id = 2, state = .Mixed},
		{id = 2, state = .Off}, // first valid entry wins
		{id = 3, state = Toggle_State(99)}, // invalid enum value ignored
	}
	frame := Frame{toggle_buttons = entries[:]}

	st0, ok0 := toggle_state_of(frame, 0)
	testing.expect(t, ok0)
	testing.expect_value(t, st0, Toggle_State.Off)

	st1, ok1 := toggle_state_of(frame, 1)
	testing.expect(t, ok1)
	testing.expect_value(t, st1, Toggle_State.On)

	st2, ok2 := toggle_state_of(frame, 2)
	testing.expect(t, ok2)
	testing.expect_value(t, st2, Toggle_State.Mixed)

	_, ok3 := toggle_state_of(frame, 3)
	testing.expect(t, !ok3)

	_, ok4 := toggle_state_of(frame, 4)
	testing.expect(t, !ok4)
}

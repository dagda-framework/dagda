#+test
package sdlhost

import "core:testing"

// The suite is an ordinary build: no fingerprint, so nothing is reported and
// the CLI never checks it. (Dev builds are exercised end to end by
// tests/stale-build.)
@(test)
test_build_info_ordinary_build_reports_nothing :: proc(t: ^testing.T) {
	when BUILD_SOURCE_FINGERPRINT == "" {
		info, ok := build_info()
		testing.expect(t, !ok)
		testing.expect_value(t, info, Build_Info{source_dir = BUILD_SOURCE_DIR, dagda_root = BUILD_ROOT})
	} else {
		info, ok := build_info()
		testing.expect(t, ok)
		testing.expect_value(t, info.fingerprint, BUILD_SOURCE_FINGERPRINT)
	}
}

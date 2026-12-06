package sdlhost

// Which sources this executable was built from (#167).
//
// A development build passes the fingerprint of its package's sources, the
// package directory and the Dagda checkout as defines; `dagda dev` and the
// rebuild command the `dagda` CLI prints do this (tools/devloop
// build_command):
//
//	-define:DAGDA_SOURCE_FINGERPRINT=fnv1a64:...
//	-define:DAGDA_SOURCE_DIR=/abs/path/to/package
//	-define:DAGDA_BUILD_ROOT=/abs/path/to/dagda
//
// The host reports them to driver clients (the "build" key of the about
// reply), so the CLI can refuse to drive a build whose sources changed after
// it was built. An ordinary build defines none of them, reports nothing, and
// is never checked.

// Fingerprint of the package sources the build was made from; "" in an
// ordinary build.
BUILD_SOURCE_FINGERPRINT :: #config(DAGDA_SOURCE_FINGERPRINT, "")
// Absolute package directory the build was made from.
BUILD_SOURCE_DIR :: #config(DAGDA_SOURCE_DIR, "")
// Absolute Dagda checkout the build was made against.
BUILD_ROOT :: #config(DAGDA_BUILD_ROOT, "")

Build_Info :: struct {
	fingerprint: string,
	source_dir:  string,
	dagda_root:  string,
}

// build_info returns the build's source record; ok is false for an ordinary
// (non-development) build, which carries no fingerprint.
build_info :: proc() -> (info: Build_Info, ok: bool) {
	info = {fingerprint = BUILD_SOURCE_FINGERPRINT, source_dir = BUILD_SOURCE_DIR, dagda_root = BUILD_ROOT}
	return info, len(info.fingerprint) > 0
}

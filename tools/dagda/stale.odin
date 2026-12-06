package main

// The stale build check (#167, docs/cli.md "Stale builds").
//
// A development build reports which sources it was built from in its about
// reply ("build": fingerprint, package directory, Dagda checkout; see
// sdlhost.build_info). Before a command sends anything to the app, the CLI
// fingerprints those sources again (devloop.source_fingerprint, the same
// hash `dagda dev` builds with). If they changed since the build, it refuses
// with Stale_Build and the exact command that rebuilds this executable from
// the current sources; --allow-stale drives the old build anyway. An app
// that reports no build (an ordinary build, or one from before v0.6.0) is
// never checked.

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "dagda:dagda/driver"
import "dagda:tools/devloop"

Stale :: struct {
	stale:              bool,
	build_fingerprint:  string,
	source_fingerprint: string, // "" when the sources cannot be read
	source_dir:         string,
}

// The about reply's "build" object, when the app is a development build.
about_build :: proc(t: ^Target) -> (build: json.Object, ok: bool) {
	if t.about == nil {
		return nil, false
	}
	build, ok = t.about["build"].(json.Object)
	if !ok {
		return nil, false
	}
	fp, has := build["fingerprint"].(json.String)
	return build, has && len(fp) > 0
}

// check_build compares the app's build with its sources now. On a stale
// build it fails with Stale_Build, unless --allow-stale, in which case the
// command goes ahead and its result carries t.stale.
check_build :: proc(o: ^Options, t: ^Target) -> (err: Cli_Error, failed: bool) {
	build, ok := about_build(t)
	if !ok {
		return {}, false
	}
	str :: proc(o: json.Object, k: string) -> string {
		s, _ := o[k].(json.String)
		return string(s)
	}
	built := str(build, "fingerprint")
	dir := str(build, "source_dir")
	now := len(dir) > 0 ? devloop.source_fingerprint(dir, context.temp_allocator) : ""
	if now == built {
		return {}, false
	}
	// Kept past this call: cloned out of the discovery arena and temp.
	t.stale = {stale = true, build_fingerprint = strings.clone(built), source_fingerprint = strings.clone(now), source_dir = strings.clone(dir)}
	if o.allow_stale {
		return {}, false
	}

	name := len(t.app) > 0 ? t.app : "the app"
	err = {code = "Stale_Build", phase = "connect"}
	if len(now) == 0 {
		// devloop.source_fingerprint is "" when the scan is incomplete
		// (unreadable, or nested too deep): not known to be fresh.
		err.message = fmt.tprintf("cannot fingerprint the sources %s was built from (%s: unreadable, or nested deeper than the source scan), so its build cannot be checked", name, dir)
		err.hint = "pass --allow-stale to drive this build anyway"
	} else {
		err.message = fmt.tprintf("%s was built from older sources than %s", name, dir)
		argv, why := rebuild_command(str(build, "dagda_root"), dir, t.exe, now)
		if len(argv) > 0 {
			err.rebuild = devloop.command_line(argv, context.temp_allocator)
			err.rebuild_argv = argv
			err.hint = "run the rebuild command (stop the app first where a running executable cannot be replaced), restart the app, and run this again; or pass --allow-stale to drive this build anyway"
		} else {
			err.hint = fmt.tprintf("rebuild %s from %s (%s), restart it, and run this again; or pass --allow-stale to drive this build anyway", name, dir, why)
		}
	}
	return err, true
}

// The command that rebuilds exe from dir as a development build of the
// current sources: the same command `dagda dev` uses, against the Dagda
// checkout and pinned compiler the app was built with.
rebuild_command :: proc(dagda_root, dir, exe, fingerprint: string) -> (argv: []string, why: string) {
	if len(exe) == 0 {
		return nil, "the app did not report its executable"
	}
	root := dagda_root
	if len(root) == 0 {
		// A dev build from before DAGDA_BUILD_ROOT: the checkout this CLI
		// would build against.
		r, rerr := devloop.find_dagda_root("", "", "", context.temp_allocator)
		if len(rerr) > 0 {
			return nil, rerr
		}
		root = r
	}
	tc, terr := devloop.find_toolchain(root, context.temp_allocator)
	if len(terr) > 0 {
		return nil, terr
	}
	return devloop.build_command(tc, dir, exe, fingerprint, context.temp_allocator), ""
}

// ,"build":{...} for the app object, when the app reported one.
write_build :: proc(b: ^strings.Builder, t: ^Target) {
	build, ok := about_build(t)
	if !ok {
		return
	}
	strings.write_string(b, `,"build":`)
	write_value(b, build)
}

// ,"stale":{...} for a result driven with --allow-stale.
write_stale :: proc(b: ^strings.Builder, t: ^Target) {
	if t == nil || !t.stale.stale {
		return
	}
	strings.write_string(b, `,"stale":{"build_fingerprint":`)
	driver.write_json_string(b, t.stale.build_fingerprint)
	strings.write_string(b, `,"source_fingerprint":`)
	driver.write_json_string(b, t.stale.source_fingerprint)
	strings.write_string(b, `,"source_dir":`)
	driver.write_json_string(b, t.stale.source_dir)
	strings.write_byte(b, '}')
}

// The Stale_Build fields of an error object.
write_stale_error :: proc(b: ^strings.Builder, t: ^Target, e: Cli_Error) {
	if e.code != "Stale_Build" || t == nil {
		return
	}
	strings.write_string(b, `,"build_fingerprint":`)
	driver.write_json_string(b, t.stale.build_fingerprint)
	strings.write_string(b, `,"source_fingerprint":`)
	driver.write_json_string(b, t.stale.source_fingerprint)
	strings.write_string(b, `,"source_dir":`)
	driver.write_json_string(b, t.stale.source_dir)
	if len(e.rebuild) > 0 {
		strings.write_string(b, `,"rebuild":`)
		driver.write_json_string(b, e.rebuild)
		strings.write_string(b, `,"rebuild_argv":[`)
		for a, i in e.rebuild_argv {
			if i > 0 { strings.write_byte(b, ',') }
			driver.write_json_string(b, a)
		}
		strings.write_byte(b, ']')
	}
}

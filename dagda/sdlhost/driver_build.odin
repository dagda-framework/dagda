package sdlhost

import "core:fmt"

// DRIVER_ENABLED controls whether the local driver socket (--socket,
// --driver, --auth-token-file) and synthetic stdin control (--control-stdin)
// are compiled into the host (#354).
//
// Default is true so existing builds keep today's behaviour unchanged. Pass
// -define:DAGDA_DRIVER=false for release builds that hold private content and
// must not expose a local driver socket or control channel from the command
// line (see docs/driver-permissions.md).
DRIVER_ENABLED :: #config(DAGDA_DRIVER, true)

@(private = "package")
driver_flag_is_disabled :: proc(id: Host_Flag_Id) -> bool {
	when DRIVER_ENABLED {
		return false
	} else {
		#partial switch id {
		case .Socket, .Driver, .Control_Stdin, .Auth_Token_File:
			return true
		}
		return false
	}
}

@(private = "package")
driver_report_disabled_flag :: proc(flag: string) {
	fmt.eprintf("dagda: %s is disabled in this build (compiled with -define:DAGDA_DRIVER=false)\n", flag)
}

// driver_check_run_options refuses driver socket and control-stdin options
// passed directly in Run_Options when compiled with -define:DAGDA_DRIVER=false.
@(private = "package")
driver_check_run_options :: proc(opts: Run_Options) -> bool {
	when DRIVER_ENABLED {
		return true
	} else {
		if opts.driver_auto {
			driver_report_disabled_flag("--driver")
			return false
		}
		if len(opts.socket_path) > 0 {
			driver_report_disabled_flag("--socket")
			return false
		}
		if opts.control_stdin {
			driver_report_disabled_flag("--control-stdin")
			return false
		}
		if len(opts.auth_token_file) > 0 {
			driver_report_disabled_flag("--auth-token-file")
			return false
		}
		return true
	}
}

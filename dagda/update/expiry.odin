package update

import "core:time"

// Signed manifest expiry (#372, docs/updates.md).
//
// Manifests carry a signed "expires" RFC 3339 timestamp inside update.json.
// Because the signature covers the exact bytes of update.json, tampering with
// "expires" breaks the Ed25519 signature before the JSON is parsed.
//
// Clock tolerance defaults to 24 hours: desktop clocks can be off by up to a
// timezone offset (dual-boot Windows/Linux local-vs-UTC BIOS clock, or a
// laptop waking from sleep before NTP syncs), while 24 hours is still small
// compared to a normal 14-30 day manifest lifetime.

DEFAULT_CLOCK_TOLERANCE :: 24 * time.Hour
MAX_EXPIRES_BYTES :: 64

// Now_Proc returns the current UTC wall-clock time. Used by Config.now in
// deterministic tests; nil in Config means time.now().
Now_Proc :: #type proc(data: rawptr) -> time.Time

// parse_rfc3339 strictly parses an RFC 3339 timestamp with an explicit
// timezone ("Z"/"z" or "+HH:MM"/"-HH:MM") into a UTC time.Time. Trailing
// characters, missing timezones, invalid calendar dates, out-of-range offsets,
// and timestamps outside time.Time's representable range are rejected.
parse_rfc3339 :: proc(s: string) -> (t: time.Time, ok: bool) {
	if len(s) < 20 || len(s) > MAX_EXPIRES_BYTES {
		return {}, false
	}
	year, y_ok := parse_fixed_digits(s[0:4])
	if !y_ok || s[4] != '-' {
		return {}, false
	}
	month, mo_ok := parse_fixed_digits(s[5:7])
	if !mo_ok || s[7] != '-' {
		return {}, false
	}
	day, d_ok := parse_fixed_digits(s[8:10])
	if !d_ok || (s[10] != 'T' && s[10] != 't') {
		return {}, false
	}
	hour, h_ok := parse_fixed_digits(s[11:13])
	if !h_ok || s[13] != ':' {
		return {}, false
	}
	minute, mi_ok := parse_fixed_digits(s[14:16])
	if !mi_ok || s[16] != ':' {
		return {}, false
	}
	second, s_ok := parse_fixed_digits(s[17:19])
	if !s_ok {
		return {}, false
	}
	// RFC 3339 allows leap second 60 at 23:59:60 (or any :59:60 with offset);
	// smear to 59 to match core:time.
	if minute == 59 && second == 60 {
		second = 59
	}
	if hour > 23 || minute > 59 || second > 59 || month < 1 || month > 12 || day < 1 {
		return {}, false
	}
	idx := 19
	nanos := 0
	if idx < len(s) && s[idx] == '.' {
		idx += 1
		frac_start := idx
		scale := 100_000_000
		for idx < len(s) && s[idx] >= '0' && s[idx] <= '9' {
			if scale > 0 {
				nanos += int(s[idx] - '0') * scale
				scale /= 10
			}
			idx += 1
		}
		if idx == frac_start {
			return {}, false // trailing '.' with no digits
		}
	}
	if idx >= len(s) {
		return {}, false
	}
	offset_minutes := 0
	switch s[idx] {
	case 'Z', 'z':
		idx += 1
	case '+', '-':
		sign := s[idx] == '-' ? -1 : 1
		if len(s) - idx != 6 || s[idx + 3] != ':' {
			return {}, false
		}
		oh, oh_ok := parse_fixed_digits(s[idx + 1 : idx + 3])
		om, om_ok := parse_fixed_digits(s[idx + 4 : idx + 6])
		if !oh_ok || !om_ok || oh > 23 || om > 59 {
			return {}, false
		}
		offset_minutes = sign * (oh * 60 + om)
		idx += 6
	case:
		return {}, false
	}
	if idx != len(s) {
		return {}, false
	}
	// Keep well inside i64 nanosecond range (~1678..2262) so UTC offset
	// adjustment and expiry diffs cannot overflow.
	if year < 1970 || year > 2260 {
		return {}, false
	}
	base, dt_ok := time.datetime_to_time(year, month, day, hour, minute, second, nanos)
	if !dt_ok {
		return {}, false
	}
	base._nsec -= i64(offset_minutes) * i64(time.Minute)
	return base, true
}

@(private = "file")
parse_fixed_digits :: proc(s: string) -> (val: int, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		val = val * 10 + int(c - '0')
	}
	return val, true
}

// check_expiry enforces the signed manifest expiry policy.
//
//   - If has_expires is false: refused with Bad_Manifest unless
//     allow_no_expiry is true (legacy pre-#372 manifests).
//   - If has_expires is true: refused with Manifest_Expired when now is more
//     than tolerance past expires (even if allow_no_expiry is true).
check_expiry :: proc(
	expires: time.Time,
	has_expires: bool,
	now: time.Time,
	tolerance: time.Duration,
	allow_no_expiry: bool,
) -> (err: Error, detail: string) {
	if !has_expires {
		if allow_no_expiry {
			return .None, ""
		}
		return .Bad_Manifest, "manifest has no \"expires\" timestamp"
	}
	if now._nsec <= expires._nsec {
		return .None, ""
	}
	tol := tolerance > 0 ? u64(tolerance) : 0
	elapsed := u64(now._nsec - expires._nsec)
	if elapsed > tol {
		return .Manifest_Expired, "the update manifest has expired; check your system clock or try again later"
	}
	return .None, ""
}

// check_issued_future refuses a manifest whose signed "issued" timestamp is
// more than tolerance ahead of now. Bounding "issued" during key-rotation
// staging prevents a far-future timestamp (e.g. year 2099) from freezing
// monotonic staging against later replacements or cancellations.
check_issued_future :: proc(
	issued: time.Time,
	has_issued: bool,
	now: time.Time,
	tolerance: time.Duration,
) -> (err: Error, detail: string) {
	if !has_issued {
		return .None, ""
	}
	if issued._nsec <= now._nsec {
		return .None, ""
	}
	tol := tolerance > 0 ? u64(tolerance) : 0
	ahead := u64(issued._nsec - now._nsec)
	if ahead > tol {
		return .Bad_Manifest, "manifest \"issued\" timestamp is in the future beyond clock_tolerance"
	}
	return .None, ""
}

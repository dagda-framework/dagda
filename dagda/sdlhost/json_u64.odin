package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:slice"
import "core:strings"
import "dagda:dagda/driver"

// Object IDs are u64, but the JSON parser reads integers as i64. Before a
// script or a tree is parsed, every integer literal above max(i64) (all of
// them object IDs: generated menu titles count down from max(u64)) becomes a
// tagged string, so it is matched exactly as text and never misread.
//
// The tag is a string beginning with NUL. To keep it apart from real
// strings, every string the input holds that begins with NUL gets one more
// NUL in front (reversibly): after the pass, a string beginning "\x00u64:"
// is always a tag, and one beginning "\x00\x00" is the input's string with
// one NUL less (json_str). json_id reads tags; json_write_value writes tags
// as numbers and strings as they were. Never marshal a value from this pass.
U64_TAG :: "\x00u64:"

// json_lossless_integers returns data with those literals tagged (in the
// temp allocator), or the first integer that is no u64 or i64 at all.
json_lossless_integers :: proc(data: string) -> (out: string, bad: string, ok: bool) {
	b := strings.builder_make(context.temp_allocator)
	t := json.make_tokenizer(data, .JSON, true)
	copied := 0
	for {
		tok, err := json.get_token(&t)
		if err != .None {
			break
		}
		if tok.kind == .String {
			// A string starting with NUL (raw JSON "\u0000...") gains one.
			if strings.has_prefix(tok.text, `"\u0000`) {
				strings.write_string(&b, data[copied:tok.offset + 1])
				strings.write_string(&b, `\u0000`)
				copied = tok.offset + 1
			}
			continue
		}
		if tok.kind != .Integer {
			continue
		}
		if _, small := strconv.parse_i64(tok.text); small {
			continue
		}
		if _, big := strconv.parse_u64(tok.text); !big || tok.text[0] == '-' {
			return "", tok.text, false
		}
		strings.write_string(&b, data[copied:tok.offset])
		strings.write_string(&b, `"\u0000u64:`)
		strings.write_string(&b, tok.text)
		strings.write_byte(&b, '"')
		copied = tok.offset + len(tok.text)
	}
	if copied == 0 && strings.builder_len(b) == 0 {
		return data, "", true
	}
	strings.write_string(&b, data[copied:])
	return strings.to_string(b), "", true
}


// json_source_string is a string the input actually wrote: not a tagged
// integer (which is a json.String only inside the pass), with an escaped
// NUL-initial string unwrapped. Read typed string fields with this.
json_source_string :: proc(v: json.Value) -> (string, bool) {
	s, ok := v.(json.String)
	if !ok || strings.has_prefix(string(s), U64_TAG) {
		return "", false
	}
	return json_str(string(s)), true
}

// json_str is the input's string for a string value from the pass.
json_str :: proc(s: string) -> string {
	if strings.has_prefix(s, "\x00\x00") {
		return s[1:]
	}
	return s
}

// json_parse parses JSON text through the pass. The value is in allocator.
json_parse :: proc(text: string, allocator := context.allocator) -> (v: json.Value, ok: bool) {
	tagged, _, lossless := json_lossless_integers(text)
	if !lossless {
		return nil, false
	}
	err: json.Error
	v, err = json.parse_string(tagged, .JSON, true, allocator)
	return v, err == .None
}

// json_write_value writes a value from the pass as JSON: tags as the
// numbers they stand for, strings as the input had them, object keys sorted.
json_write_value :: proc(b: ^strings.Builder, v: json.Value) {
	switch x in v {
	case json.Null:
		strings.write_string(b, "null")
	case json.Boolean:
		strings.write_string(b, x ? "true" : "false")
	case json.Integer:
		fmt.sbprintf(b, "%d", x)
	case json.Float:
		buf: [64]u8
		f := strconv.write_float(buf[:], f64(x), 'g', -1, 64)
		strings.write_string(b, f[0] == '+' ? f[1:] : f) // write_float signs positives
	case json.String:
		if id, is_tag := json_id(x); is_tag && strings.has_prefix(string(x), U64_TAG) {
			fmt.sbprintf(b, "%d", id)
		} else {
			driver.write_json_string(b, json_str(string(x)))
		}
	case json.Array:
		strings.write_byte(b, '[')
		for e, i in x {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			json_write_value(b, e)
		}
		strings.write_byte(b, ']')
	case json.Object:
		keys := make([dynamic]string, 0, len(x), context.temp_allocator)
		for k in x {
			append(&keys, k)
		}
		slice.sort(keys[:])
		strings.write_byte(b, '{')
		for k, i in keys {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			driver.write_json_string(b, json_str(k))
			strings.write_byte(b, ':')
			json_write_value(b, x[k])
		}
		strings.write_byte(b, '}')
	}
}

// json_id reads an object ID exactly (never through f64).
json_id :: proc(v: json.Value) -> (u64, bool) {
	#partial switch n in v {
	case json.Integer:
		return u64(n), n >= 0
	case json.String:
		if strings.has_prefix(string(n), U64_TAG) {
			return strconv.parse_u64(string(n)[len(U64_TAG):])
		}
	}
	return 0, false
}

// json_id_value is the selector value for id: an integer up to max(i64),
// above that the tagged form (see U64_TAG).
json_id_value :: proc(id: u64) -> json.Value {
	if id <= u64(max(i64)) {
		return json.Integer(i64(id))
	}
	return json.String(fmt.tprintf("%s%d", U64_TAG, id))
}

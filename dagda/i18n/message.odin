package i18n

import "core:strings"

Arg :: struct { name, value: string }

// Consume one balanced {body}; all indices are UTF-8 byte offsets.
braced :: proc(input: string) -> (body, rest: string, ok: bool) {
	if len(input) == 0 || input[0] != '{' { return }
	depth := 1
	for i := 1; i < len(input); i += 1 {
		switch input[i] {
		case '{': depth += 1
		case '}':
			depth -= 1
			if depth == 0 { return input[1:i], input[i+1:], true }
		}
	}
	return
}

decimal_equal :: proc(a, b: Decimal) -> bool {
	af := strings.trim_right(a.fraction, "0")
	bf := strings.trim_right(b.fraction, "0")
	return a.whole == b.whole && af == bf && (a.negative == b.negative || (a.whole == "0" && af == ""))
}

render :: proc(out: ^strings.Builder, tag, message: string, args: []Arg, pound: string, depth: int) -> bool {
	if depth > 32 { return false }
	s := message
	for len(s) > 0 {
		start := 0
		for start < len(s) && s[start] != '{' && s[start] != '}' && s[start] != '#' { start += 1 }
		strings.write_string(out, s[:start])
		s = s[start:]
		if len(s) == 0 { break }
		if s[0] == '#' {
			strings.write_string(out, pound)
			s = s[1:]
			continue
		}
		expr, rest, valid := braced(s)
		if !valid { return false }
		s = rest
		name, comma, options := strings.partition(expr, ",")
		value: string
		found := false
		for arg in args {
			if strings.trim_space(name) == arg.name { value = arg.value; found = true; break }
		}
		if !found { return false }
		if comma == "" { strings.write_string(out, value); continue }
		kind, sep, branches := strings.partition(options, ",")
		if sep == "" { return false }
		selector, number := value, pound
		plural_value: Decimal
		is_plural := strings.trim_space(kind) == "plural"
		switch strings.trim_space(kind) {
		case "plural":
			ok: bool
			plural_value, ok = parse_decimal(value)
			if !ok { return false }
			selector = plural(tag, value)
			number = format_number(tag, value)
		case "select":
		case: return false
		}
		chosen, fallback: string
		matched, exact, has_other := false, false, false
		for {
			branches = strings.trim_space(branches)
			if len(branches) == 0 { break }
			open := strings.index_byte(branches, '{')
			if open < 1 { return false }
			label := strings.trim_space(branches[:open])
			body, tail, ok := braced(branches[open:])
			if !ok { return false }
			if is_plural && strings.has_prefix(label, "=") {
				explicit, valid := parse_decimal(label[1:])
				if !valid { return false }
				if decimal_equal(plural_value, explicit) { chosen = body; matched = true; exact = true }
			} else if !exact && label == selector { chosen = body; matched = true }
			if label == "other" { fallback = body; has_other = true }
			branches = tail
		}
		if !has_other || !render(out, tag, matched ? chosen : fallback, args, number, depth+1) { return false }
	}
	return true
}

format_message :: proc(tag, message: string, args: []Arg) -> (string, bool) {
	b := strings.builder_make(context.temp_allocator)
	if !render(&b, tag, message, args, "#", 0) { return "", false }
	return strings.to_string(b), true
}

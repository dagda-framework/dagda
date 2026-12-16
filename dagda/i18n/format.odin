package i18n

import "core:fmt"
import "core:strings"
import "core:sync"

Unit :: enum {Second, Minute, Hour, Day, Week, Month, Year}
categories :: [?]string{"zero", "one", "two", "few", "many", "other"}

Plural_Rule :: struct {
	category: string,
	low, high: int,
	mod100, no_fraction_digits: bool,
}
Locale_Data :: struct {
	tag, decimal, group, minus, percent_suffix: string,
	date_pattern, time_pattern, am, pm: string,
	rules: []Plural_Rule,
	relative: [Unit][2][6]string,
}

language :: proc(tag: string) -> string {
	for ch, i in tag {
		if ch == '-' || ch == '_' || ch == '.' || ch == '@' { return tag[:i] }
	}
	return tag
}

when ODIN_DEBUG { fallback_warning: sync.Once }

locale_data :: proc(tag: string) -> ^Locale_Data {
	for &d in DATA {
		if strings.equal_fold(d.tag, language(tag)) { return &d }
	}
	when ODIN_DEBUG {
		missing := tag
		sync.once_do(&fallback_warning, proc(data: rawptr) {
			fmt.eprintf("dagda/i18n: no CLDR data for %s; using English plurals and formats\n", (^string)(data)^)
		}, &missing)
	}
	return &DATA[0]
}

is_rtl :: proc(tag: string) -> bool {
	name := canonical(tag)
	lang, _, tail := strings.partition(name, "-")
	// An explicit script subtag decides (ar-Latn is left to right).
	for tail != "" {
		sub: string
		sub, _, tail = strings.partition(tail, "-")
		if len(sub) == 1 { break } // extensions and private use
		if len(sub) == 4 {
			switch sub {
			case "arab", "hebr", "thaa", "syrc", "nkoo", "adlm", "rohg": return true
			}
			return false
		}
	}
	// "iw" is the legacy code for Hebrew that some platforms still report.
	for code in ([?]string{"ar", "he", "iw", "fa", "ur", "ps", "sd", "ug", "yi", "dv", "ckb"}) {
		if lang == code { return true }
	}
	return false
}

// Decimal inputs retain visible fractional digits (1 and 1.0 can select different forms).
Decimal :: struct { whole, fraction: string, negative: bool }

parse_decimal :: proc(input: string) -> (d: Decimal, ok: bool) {
	s := input
	if len(s) > 0 && s[0] == '-' { d.negative = true; s = s[1:] }
	point: string
	d.whole, point, d.fraction = strings.partition(s, ".")
	if len(d.whole) == 0 || (point != "" && len(d.fraction) == 0) { return {}, false }
	for part in ([2]string{d.whole, d.fraction}) {
		for c in part { if c < '0' || c > '9' { return {}, false } }
	}
	for len(d.whole) > 1 && d.whole[0] == '0' { d.whole = d.whole[1:] }
	return d, true
}

plural :: proc(tag, decimal: string) -> string {
	d, ok := parse_decimal(decimal)
	if !ok { return "other" }
	data := locale_data(tag)
	for c in d.fraction { if c != '0' { return "other" } }
	last_two := 0
	for c in d.whole { last_two = (last_two * 10 + int(c - '0')) % 100 }
	for rule in data.rules {
		if rule.no_fraction_digits && len(d.fraction) > 0 { continue }
		if !rule.mod100 && len(d.whole) > 2 { continue }
		if rule.low <= last_two && last_two <= rule.high { return rule.category }
	}
	return "other"
}

// Results of format_* live in the temporary allocator. Input precision is preserved.
format_number :: proc(tag, decimal: string, percent := false) -> string {
	d, ok := parse_decimal(decimal)
	if !ok { return decimal }
	data := locale_data(tag)
	if percent {
		n := min(2, len(d.fraction))
		zeros := "00"
		d.whole = fmt.tprintf("%s%s%s", d.whole, d.fraction[:n], zeros[:2-n])
		for len(d.whole) > 1 && d.whole[0] == '0' { d.whole = d.whole[1:] }
		d.fraction = d.fraction[n:]
	}
	b := strings.builder_make(context.temp_allocator)
	if d.negative { strings.write_string(&b, data.minus) }
	for c, i in d.whole {
		if i > 0 && (len(d.whole)-i)%3 == 0 { strings.write_string(&b, data.group) }
		strings.write_rune(&b, c)
	}
	if len(d.fraction) > 0 {
		strings.write_string(&b, data.decimal)
		strings.write_string(&b, d.fraction)
	}
	if percent { strings.write_string(&b, data.percent_suffix) }
	return strings.to_string(b)
}

calendar_format :: proc(data: ^Locale_Data, pattern: string, year, month, day, hour, minute: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(pattern); {
		j := i+1
		for j < len(pattern) && pattern[j] == pattern[i] { j += 1 }
		token := pattern[i:j]
		value: int
		switch token {
		case "y": value = year
		case "yy": value = year%100
		case "M", "MM": value = month
		case "d", "dd": value = day
		case "H", "HH": value = hour
		case "h": value = (hour+11)%12 + 1
		case "mm": value = minute
		case "a":
			strings.write_string(&b, hour < 12 ? data.am : data.pm)
			i = j
			continue
		case:
			strings.write_string(&b, token)
			i = j
			continue
		}
		fmt.sbprintf(&b, len(token) == 2 ? "%02d" : "%d", value)
		i = j
	}
	return strings.to_string(b)
}

format_date :: proc(tag: string, year, month, day: int) -> string {
	d := locale_data(tag)
	return calendar_format(d, d.date_pattern, year, month, day, 0, 0)
}

format_time :: proc(tag: string, hour, minute: int) -> string {
	d := locale_data(tag)
	return calendar_format(d, d.time_pattern, 0, 0, 0, hour, minute)
}

format_relative :: proc(tag: string, amount: int, unit: Unit) -> string {
	magnitude := strings.trim_prefix(fmt.tprintf("%d", amount), "-")
	form := plural(tag, magnitude)
	patterns := locale_data(tag).relative[unit][int(amount >= 0)]
	for category, i in categories {
		if category == form {
			pattern := patterns[i]
			if pattern == "" { pattern = patterns[5] }
			result, _ := strings.replace_all(pattern, "{0}", format_number(tag, magnitude), context.temp_allocator)
			return result
		}
	}
	return ""
}

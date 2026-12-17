package i18n

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:strings"

Bundle :: struct {
	// Set before loading. The source tag must have a catalogue.
	source: string,
	development: bool,
	catalogues: map[string]json.Object,
	reported: map[string]bool,
}

canonical :: proc(tag: string) -> string {
	end := len(tag)
	for ch, i in tag { if ch == '.' || ch == '@' { end = i; break } }
	s := strings.to_lower(tag[:end], context.temp_allocator)
	result, _ := strings.replace_all(s, "_", "-", context.temp_allocator)
	return result
}

// Parses one UTF-8 JSON file. The bundle owns its own copy and rejects duplicate locales.
load :: proc(b: ^Bundle, tag, data: string) -> bool {
	name := canonical(tag)
	if name == "" || name in b.catalogues { return false }
	value, err := json.parse_string(data, .JSON)
	if err != nil { return false }
	obj, ok := value.(json.Object)
	if ok {
		for _, v in obj { if _, text := v.(string); !text { ok = false; break } }
	}
	if !ok { json.destroy_value(value); return false }
	b.catalogues[strings.clone(name)] = obj
	return true
}

destroy :: proc(b: ^Bundle) {
	for k, obj in b.catalogues { delete(k); json.destroy_value(json.Value(obj)) }
	delete(b.catalogues)
	for k in b.reported { delete(k) }
	delete(b.reported)
	b^ = {}
}

parent_tag :: proc(tag: string) -> string {
	pos := strings.last_index_byte(tag, '-')
	if pos < 0 { return "" }
	return tag[:pos]
}

// Returns the best loaded tag in preference order; borrows catalogue keys.
choose :: proc(b: ^Bundle, preferred: []string) -> string {
	if tag, ok := match(b, preferred); ok { return tag }
	return b.source
}

// Like choose, but reports when no loaded catalogue matches.
match :: proc(b: ^Bundle, preferred: []string) -> (string, bool) {
	for preference in preferred {
		for tag := canonical(preference); tag != ""; tag = parent_tag(tag) {
			for name in b.catalogues { if name == tag { return name, true } }
		}
	}
	return "", false
}

lookup :: proc(b: ^Bundle, locale, id: string) -> (message, message_locale: string) {
	source := canonical(b.source)
	for tag := canonical(locale); tag != ""; tag = parent_tag(tag) {
		if entries, loaded := b.catalogues[tag]; loaded {
			if v, found := entries[id]; found { return v.(string), tag }
		}
	}
	if b.development {
		diagnostic := fmt.tprintf("%s: %s", canonical(locale), id)
		if !(diagnostic in b.reported) {
			b.reported[strings.clone(diagnostic)] = true
			log.warnf("Missing translation for %s", diagnostic)
		}
	}
	if entries, loaded := b.catalogues[source]; loaded {
		if v, found := entries[id]; found { return v.(string), source }
	}
	return id, source
}

// Marks literal catalogue IDs for dagda-package i18n.
key :: proc "contextless" (id: string) -> string { return id }

tr :: proc(b: ^Bundle, locale, id: string, args: []Arg = nil) -> string {
	message, tag := lookup(b, locale, id)
	result, ok := format_message(tag, message, args)
	return ok ? result : message
}

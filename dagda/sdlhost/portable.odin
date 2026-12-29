package sdlhost

// Portable tests (#166): a short line-based language that compiles to the
// #147 script steps, so the same file runs through the same runtime on every
// desktop host (`app --script counter.dtest`). See docs/scripts.md.
//
//     test "add one"
//       expect text "counter.value" == "0"
//       tap "counter.increment"
//       expect text "counter.value" == "1"
//
// Each compiled step is named by its source text and remembers its line, so a
// failure names the file, line and test it came from.

import "core:fmt"
import "core:strconv"
import "core:strings"
import "dagda:dagda/driver"

// Portable_Source is where a compiled step came from. text and test borrow
// the source, which Script_Run keeps until script_destroy.
Portable_Source :: struct {
	line: int,
	text: string,
	test: string,
}

@(private = "file")
Tok_Kind :: enum {
	Word, // bare word: verbs, keywords, key names, edit names, numbers
	Str,  // "quoted", with \" \\ \n \t escapes
	Id,   // #12
}

@(private = "file")
Tok :: struct {
	kind: Tok_Kind,
	text: string, // Word/Id: as written (Id without '#'); Str: unescaped (temp)
}

@(private = "file")
Line_Cursor :: struct {
	toks: []Tok,
	at:   int,
	err:  string,
}

@(private = "file")
tokenize :: proc(line: string) -> (toks: [dynamic]Tok, err: string) {
	toks.allocator = context.temp_allocator
	i := 0
	for i < len(line) {
		c := line[i]
		if c == ' ' || c == '\t' {
			i += 1
			continue
		}
		if c == '"' {
			b := strings.builder_make(context.temp_allocator)
			j := i + 1
			closed := false
			for j < len(line) {
				d := line[j]
				if d == '\\' && j + 1 < len(line) {
					switch line[j + 1] {
					case 'n':
						strings.write_byte(&b, '\n')
					case 't':
						strings.write_byte(&b, '\t')
					case:
						strings.write_byte(&b, line[j + 1])
					}
					j += 2
					continue
				}
				if d == '"' {
					closed = true
					break
				}
				strings.write_byte(&b, d)
				j += 1
			}
			if !closed {
				return toks, "a string is not closed"
			}
			append(&toks, Tok{.Str, strings.to_string(b)})
			i = j + 1
			continue
		}
		j := i
		for j < len(line) && line[j] != ' ' && line[j] != '\t' && line[j] != '"' {
			j += 1
		}
		word := line[i:j]
		if word[0] == '#' {
			if len(word) == 1 {
				return toks, "'#' needs an object ID, as in #12"
			}
			digits := true
			for ch in word[1:] {
				digits = digits && '0' <= ch && ch <= '9'
			}
			if !digits {
				return toks, fmt.tprintf("%q is not an object ID; write #12", word)
			}
			if _, ok := strconv.parse_u64(word[1:]); !ok {
				return toks, fmt.tprintf("object ID %s is above %d, the largest object ID", word, max(u64))
			}
			append(&toks, Tok{.Id, word[1:]})
		} else {
			append(&toks, Tok{.Word, word})
		}
		i = j
	}
	return toks, ""
}

@(private = "file")
peek :: proc(c: ^Line_Cursor) -> (Tok, bool) {
	if c.at >= len(c.toks) {
		return {}, false
	}
	return c.toks[c.at], true
}

@(private = "file")
next_word :: proc(c: ^Line_Cursor, words: ..string) -> (string, bool) {
	t, ok := peek(c)
	if !ok || t.kind != .Word {
		return "", false
	}
	if len(words) > 0 {
		for w in words {
			if t.text == w {
				c.at += 1
				return t.text, true
			}
		}
		return "", false
	}
	c.at += 1
	return t.text, true
}

@(private = "file")
need_str :: proc(c: ^Line_Cursor, what: string) -> (string, bool) {
	t, ok := peek(c)
	if !ok || t.kind != .Str {
		if len(c.err) == 0 {
			c.err = fmt.tprintf("expected %s, a \"quoted\" string", what)
		}
		return "", false
	}
	c.at += 1
	return t.text, true
}

@(private = "file")
need_int :: proc(c: ^Line_Cursor, what: string) -> (int, bool) {
	t, ok := peek(c)
	if ok && t.kind == .Word {
		if n, is_n := strconv.parse_int(t.text); is_n {
			c.at += 1
			return n, true
		}
	}
	if len(c.err) == 0 {
		c.err = fmt.tprintf("expected %s, a number", what)
	}
	return 0, false
}

// target: "role" | #id, then optionally `with text "..."`. Written as the
// inside of a JSON selector object (no braces).
@(private = "file")
target :: proc(c: ^Line_Cursor, b: ^strings.Builder) -> bool {
	t, ok := peek(c)
	switch {
	case ok && t.kind == .Str:
		strings.write_string(b, `"role":`)
		driver.write_json_string(b, t.text)
	case ok && t.kind == .Id:
		fmt.sbprintf(b, `"id":%s`, t.text)
	case:
		if len(c.err) == 0 {
			c.err = "expected a target: a \"role\" or an object ID such as #12"
		}
		return false
	}
	c.at += 1
	if _, has := next_word(c, "with"); has {
		if _, is_text := next_word(c, "text"); !is_text {
			c.err = "after 'with', write text \"...\""
			return false
		}
		s := need_str(c, "the element's text") or_return
		strings.write_string(b, `,"text":`)
		driver.write_json_string(b, s)
	}
	return true
}

// condition: `text T == "v"` | `shown T` | `hidden T` | `tree has T` |
// `tree missing T` | `missing T` | `T`
@(private = "file")
condition :: proc(c: ^Line_Cursor, b: ^strings.Builder) -> bool {
	strings.write_byte(b, '{')
	if _, is_text := next_word(c, "text"); is_text {
		target(c, b) or_return
		if _, eq := next_word(c, "=="); !eq {
			c.err = "expected == after the target"
			return false
		}
		s := need_str(c, "the expected text") or_return
		strings.write_string(b, `,"text":`)
		driver.write_json_string(b, s)
	} else if w, vis := next_word(c, "shown", "hidden"); vis {
		// Painted somewhere / in the tree but not painted (a closed menu's items).
		target(c, b) or_return
		strings.write_string(b, w == "shown" ? `,"drawn":{}` : `,"drawn":null`)
	} else {
		missing := false
		if _, tree := next_word(c, "tree"); tree {
			w, has := next_word(c, "has", "missing")
			if !has {
				c.err = "after 'tree', write has or missing"
				return false
			}
			missing = w == "missing"
		} else if _, m := next_word(c, "missing"); m {
			missing = true
		}
		target(c, b) or_return
		if missing {
			strings.write_string(b, `,"missing":true`)
		}
	}
	strings.write_byte(b, '}')
	return true
}

// A driver request's id: #12 is the number, a role is a selector the
// runtime resolves to an ID when the step runs.
@(private = "file")
request_id :: proc(c: ^Line_Cursor, b: ^strings.Builder) -> bool {
	strings.write_string(b, `"id":`)
	// A bare #id is sent as is; with `with text` it is a selector, resolved
	// (and so checked) like any target.
	if t, ok := peek(c); ok && t.kind == .Id && !(c.at + 1 < len(c.toks) && c.toks[c.at + 1].kind == .Word && c.toks[c.at + 1].text == "with") {
		c.at += 1
		strings.write_string(b, t.text)
		return true
	}
	strings.write_byte(b, '{')
	target(c, b) or_return
	strings.write_byte(b, '}')
	return true
}

// `-> ok` (the default) | `-> refused ERROR`
@(private = "file")
reply :: proc(c: ^Line_Cursor, b: ^strings.Builder) -> bool {
	if _, arrow := next_word(c, "->"); !arrow {
		return true
	}
	if _, ok := next_word(c, "ok"); ok {
		return true
	}
	if _, refused := next_word(c, "refused"); !refused {
		c.err = "after ->, write ok or refused ERROR"
		return false
	}
	e, has := next_word(c)
	if !has {
		c.err = "refused needs the error, such as Stale_Revision"
		return false
	}
	strings.write_string(b, `,"reply":{"ok":false,"error":`)
	driver.write_json_string(b, e)
	strings.write_byte(b, '}')
	return true
}

// `expect dialog [open|save]`, `expect no dialog`, and the same with wait
// and `within N ms|s` (#520): a driver {"op":"dialog"} request whose reply
// says whether a file dialog is pending, and of which kind. The wait form
// sends it again until the reply matches (a driver step with timeout_ms).
// Written as the inside of a step object, open at the end.
@(private = "file")
dialog_check :: proc(c: ^Line_Cursor, b: ^strings.Builder, pending: bool, wait: bool) -> bool {
	kind := ""
	if t, has := peek(c); pending && has && t.kind == .Word && t.text != "within" {
		if t.text != "open" && t.text != "save" {
			c.err = fmt.tprintf("a dialog is open or save, not %q", t.text)
			return false
		}
		kind = t.text
		c.at += 1
	}
	timeout := SCRIPT_WAIT_DEFAULT_MS
	if _, within := next_word(c, "within"); within {
		if !wait {
			c.err = "only wait takes within"
			return false
		}
		n := need_int(c, "the timeout") or_return
		unit, _ := next_word(c, "ms", "s")
		timeout = unit == "s" ? n * 1000 : n
	}
	strings.write_string(b, `{"driver":{"op":"dialog"},"reply":{"ok":true,"pending":`)
	strings.write_string(b, pending ? "true" : "false")
	if len(kind) > 0 {
		fmt.sbprintf(b, `,"kind":"%s"`, kind)
	}
	strings.write_byte(b, '}')
	if wait {
		fmt.sbprintf(b, `,"timeout_ms":%d`, timeout)
	}
	return true
}

// portable_compile compiles src into a #147 script (`{"steps":[...]}`) in
// out, and appends one Portable_Source per step. On error, err_line is the
// 1-based source line.
portable_compile :: proc(src: string, out: ^strings.Builder, sources: ^[dynamic]Portable_Source) -> (err_line: int, err: string) {
	strings.write_string(out, `{"steps":[`)
	first := true
	test := ""
	line_no := 0
	rest := src
	for raw in strings.split_lines_iterator(&rest) {
		line_no += 1
		text := strings.trim_space(raw)
		if len(text) == 0 || (text[0] == '#' && (len(text) == 1 || !('0' <= text[1] && text[1] <= '9'))) {
			continue // blank, or a comment: '#' not followed by a digit
		}
		toks, terr := tokenize(text)
		if len(terr) > 0 {
			return line_no, terr
		}
		c := Line_Cursor{toks = toks[:]}
		verb, _ := next_word(&c)
		if verb == "test" {
			name, ok := need_str(&c, "the test's name")
			if !ok {
				return line_no, c.err
			}
			if c.at < len(c.toks) {
				return line_no, "test takes only its name"
			}
			_ = name
			test = text // the whole `test "..."` line, borrowed from src
			continue
		}
		if len(test) == 0 {
			return line_no, "a step must follow a test \"name\" line"
		}
		// Each step is `{"VERB":..., "name": source}`; type with a target is two.
		steps := 1
		s := strings.builder_make(context.temp_allocator)
		ok := true
		switch verb {
		case "tap", "click", "right-tap", "hover":
			name := verb == "hover" ? "move" : verb == "right-tap" ? "right_click" : "click"
			fmt.sbprintf(&s, `{{"%s":{{`, name)
			ok = target(&c, &s)
			strings.write_string(&s, "}")
		case "type":
			// `type "text"` types; `type TARGET "text"` taps TARGET first.
			if t, has := peek(&c); has && (t.kind != .Str || c.at + 1 < len(c.toks)) {
				strings.write_string(&s, `{"click":{`)
				ok = target(&c, &s)
				strings.write_string(&s, "}")
				if ok {
					fmt.sbprintf(&s, `,"name":`)
					driver.write_json_string(&s, text)
					strings.write_string(&s, "},")
					steps = 2
				}
			}
			if ok {
				v, has := need_str(&c, "the text to type")
				ok = has
				strings.write_string(&s, `{"text":`)
				driver.write_json_string(&s, v)
			}
		case "key":
			t, has := peek(&c)
			if !has {
				c.err = "key needs a name, such as Enter or primary+z"
				ok = false
				break
			}
			c.at += 1
			name := strings.to_lower(t.text, context.temp_allocator)
			// `key Right times 6` is six steps, each named by this line.
			if _, times := next_word(&c, "times"); times {
				n: int
				n, ok = need_int(&c, "how many times")
				if !ok {
					break
				}
				if n < 1 || n > 1000 {
					c.err = fmt.tprintf("times takes 1 to 1000, not %d", n)
					ok = false
					break // nothing is expanded for a refused count
				}
				for _ in 1 ..< n {
					strings.write_string(&s, `{"key":`)
					driver.write_json_string(&s, name)
					strings.write_string(&s, `,"name":`)
					driver.write_json_string(&s, text)
					strings.write_string(&s, "},")
				}
				steps = n
			}
			strings.write_string(&s, `{"key":`)
			driver.write_json_string(&s, name)
		case "preedit":
			v, has := need_str(&c, "the composition text")
			ok = has
			strings.write_string(&s, `{"preedit":`)
			driver.write_json_string(&s, v)
		case "invoke":
			strings.write_string(&s, `{"invoke":{`)
			ok = target(&c, &s)
			strings.write_string(&s, "}")
			if t, has := peek(&c); ok && has && t.kind == .Word && t.text != "->" {
				c.at += 1
				action := t.text
				strings.write_string(&s, `,"action":`)
				driver.write_json_string(&s, action)
			}
			ok = ok && reply(&c, &s)
		case "expect", "wait":
			rev := false
			if verb == "expect" {
				_, rev = next_word(&c, "revision")
			}
			if rev {
				strings.write_string(&s, `{"driver":{"op":"edits",`)
				ok = request_id(&c, &s)
				strings.write_string(&s, "}")
				if _, eq := next_word(&c, "=="); ok && !eq {
					c.err = "expected == after the target"
					ok = false
				}
				n: int
				if ok {
					n, ok = need_int(&c, "the revision")
				}
				fmt.sbprintf(&s, `,"reply":{{"ok":true,"revision":%d}}`, n)
				break
			}
			if w, dlg := next_word(&c, "dialog", "no"); dlg {
				if w == "no" {
					if _, d := next_word(&c, "dialog"); !d {
						c.err = "after 'no', write dialog"
						ok = false
						break
					}
				}
				ok = dialog_check(&c, &s, w == "dialog", verb == "wait")
				break
			}
			fmt.sbprintf(&s, `{{"%s":`, verb)
			ok = condition(&c, &s)
			if _, within := next_word(&c, "within"); ok && within {
				if verb != "wait" {
					c.err = "only wait takes within"
					ok = false
					break
				}
				n: int
				n, ok = need_int(&c, "the timeout")
				unit, _ := next_word(&c, "ms", "s")
				fmt.sbprintf(&s, `,"timeout_ms":%d`, unit == "s" ? n * 1000 : n)
			}
		case "preview", "commit":
			// preview|commit TARGET EDIT rev N "text" [-> refused ERROR]
			fmt.sbprintf(&s, `{{"driver":{{"op":"%s",`, verb)
			ok = request_id(&c, &s)
			edit: string
			has: bool
			if ok {
				edit, has = next_word(&c)
				if !has || edit == "rev" {
					c.err = "expected the edit's name, such as rename"
					ok = false
				}
			}
			if _, r := next_word(&c, "rev"); ok && !r {
				c.err = "expected rev N, the base revision"
				ok = false
			}
			n: int
			if ok {
				n, ok = need_int(&c, "the base revision")
			}
			arg: string
			if ok {
				arg, ok = need_str(&c, "the edit's text")
			}
			strings.write_string(&s, `,"edit":`)
			driver.write_json_string(&s, edit)
			fmt.sbprintf(&s, `,"base_revision":%d,"argument":{{"kind":"text","text":`, n)
			driver.write_json_string(&s, arg)
			strings.write_string(&s, "}}")
			ok = ok && reply(&c, &s)
		case "answer", "cancel":
			// answer dialog "path"... [filter N] | answer dialog error "message" |
			// cancel dialog, each [-> refused ERROR]: wait for a pending file
			// dialog, then answer it through the driver (dialog-answer).
			if _, d := next_word(&c, "dialog"); !d {
				c.err = fmt.tprintf("write %s dialog", verb)
				ok = false
				break
			}
			fmt.sbprintf(&s, `{{"driver":{{"op":"dialog"}},"reply":{{"ok":true,"pending":true}},"timeout_ms":%d,"name":`, SCRIPT_WAIT_DEFAULT_MS)
			driver.write_json_string(&s, text)
			strings.write_string(&s, `},{"driver":{"op":"dialog-answer",`)
			steps = 2
			status := "ok"
			if verb == "cancel" {
				strings.write_string(&s, `"cancel":true}`)
				status = "cancelled"
			} else if _, e := next_word(&c, "error"); e {
				msg: string
				msg, ok = need_str(&c, "the error message")
				strings.write_string(&s, `"error":`)
				driver.write_json_string(&s, msg)
				strings.write_byte(&s, '}')
				status = "error"
			} else {
				strings.write_string(&s, `"paths":[`)
				count := 0
				for t, has := peek(&c); has && t.kind == .Str; t, has = peek(&c) {
					if len(t.text) == 0 {
						c.err = "a path cannot be empty"
						ok = false
						break
					}
					if count > 0 {
						strings.write_byte(&s, ',')
					}
					driver.write_json_string(&s, t.text)
					count += 1
					c.at += 1
				}
				strings.write_byte(&s, ']')
				if ok && count == 0 {
					c.err = "answer dialog needs a \"path\" (or several), or error \"message\""
					ok = false
				}
				if _, f := next_word(&c, "filter"); ok && f {
					n: int
					n, ok = need_int(&c, "the filter's index")
					fmt.sbprintf(&s, `,"filter":%d`, n)
				}
				strings.write_byte(&s, '}')
			}
			if ok {
				mark := strings.builder_len(s)
				ok = reply(&c, &s)
				if ok && strings.builder_len(s) == mark {
					fmt.sbprintf(&s, `,"reply":{{"ok":true,"status":"%s"}}`, status)
				}
			}
		case "capture", "dump":
			v, has := need_str(&c, "a file path")
			ok = has
			fmt.sbprintf(&s, `{{"%s":`, verb == "capture" ? "snap" : "tree")
			driver.write_json_string(&s, v)
		case:
			return line_no, fmt.tprintf("unknown step %q; steps are tap, right-tap, hover, type, key, preedit, invoke, expect, wait, preview, commit, answer, cancel, capture and dump", verb)
		}
		if !ok {
			return line_no, len(c.err) > 0 ? c.err : "this step is incomplete"
		}
		if c.at < len(c.toks) {
			return line_no, fmt.tprintf("unexpected %q at the end of the step", c.toks[c.at].text)
		}
		strings.write_string(&s, `,"name":`)
		driver.write_json_string(&s, text)
		strings.write_byte(&s, '}')
		if !first {
			strings.write_byte(out, ',')
		}
		first = false
		strings.write_string(out, strings.to_string(s))
		for _ in 0 ..< steps {
			append(sources, Portable_Source{line = line_no, text = text, test = test})
		}
	}
	strings.write_string(out, "]}")
	if first {
		return line_no, "no steps: write test \"name\" and then steps"
	}
	return 0, ""
}

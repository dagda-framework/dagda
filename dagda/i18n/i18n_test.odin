#+test
package i18n

import "core:testing"

@(test)
cardinal_samples :: proc(t: ^testing.T) {
	for tag in ([2]string{"de", "en"}) {
		for n in ([3]string{"1", "-1", "001"}) { testing.expect_value(t, plural(tag, n), "one") }
		for n in ([5]string{"1.0", "0", "2", "101", "1.5"}) { testing.expect_value(t, plural(tag, n), "other") }
	}
	for sample in ([?][2]string{{"0.0","zero"},{"1.0","one"},{"-2","two"},{"103.0","few"},
	                            {"10","few"},{"11","many"},{"99","many"},{"102","other"},
	                            {"3.1","other"},{"100000000000000000011","many"}}) {
		testing.expect_value(t, plural("ar", sample[0]), sample[1])
	}
	for n in ([4]string{"0", "1", "2", "0.1"}) { testing.expect_value(t, plural("ja", n), "other") }
}

@(test)
short_formats :: proc(t: ^testing.T) {
	for s in ([?][7]string{
		{"en", "1,234.50", "12.5%", "4/5/26", "12:07\u202fAM", "3 minutes ago", "in 2 days"},
		{"de", "1.234,50", "12,5\u00a0%", "05.04.26", "00:07", "vor 3 Minuten", "in 2 Tagen"},
		{"ar", "1,234.50", "12.5\u200e%\u200e", "5\u200f/4\u200f/2026", "12:07 ص", "قبل 3 دقائق", "خلال يومين"},
		{"ja", "1,234.50", "12.5%", "2026/04/05", "0:07", "3 分前", "2 日後"},
	}) {
		testing.expect_value(t, format_number(s[0], "1234.50"), s[1])
		testing.expect_value(t, format_number(s[0], "0.125", percent = true), s[2])
		testing.expect_value(t, format_date(s[0], 2026, 4, 5), s[3])
		testing.expect_value(t, format_time(s[0], 0, 7), s[4])
		testing.expect_value(t, format_relative(s[0], -3, .Minute), s[5])
		testing.expect_value(t, format_relative(s[0], 2, .Day), s[6])
	}
}

@(test)
catalogue_fallback :: proc(t: ^testing.T) {
	b := Bundle{source = "en", development = true}
	defer destroy(&b)
	testing.expect(t, load(&b, "en", `{"title":"Books","who":"{name}","count":"{n, plural, one {book} other {books}}"}`))
	testing.expect(t, load(&b, "de", `{"title":"Bücher"}`))
	testing.expect(t, load(&b, "de-AT", `{"who":"Servus {name}"}`))
	testing.expect(t, !load(&b, "de-at", "{}"))
	testing.expect(t, !load(&b, "ar", `{"key":2}`))
	testing.expect_value(t, choose(&b, {"fr", "de_AT.UTF-8"}), "de-at")
	testing.expect_value(t, tr(&b, "de-AT", "title"), "Bücher")
	testing.expect_value(t, tr(&b, "de-AT", "who", {{"name","Ada"}}), "Servus Ada")
	for _ in 0..<2 { testing.expect_value(t, tr(&b, "ja", "count", {{"n","1"}}), "book") }
	testing.expect_value(t, len(b.reported), 1)
}

@(test)
nested_select :: proc(t: ^testing.T) {
	msg := "{type, select, shelf {{n, plural, one {# book} other {# books}} for {name}} other {Empty}}"
	text, ok := format_message("en", msg, {{"name","Jo"}, {"type","shelf"}, {"n","2"}})
	testing.expect(t, ok)
	testing.expect_value(t, text, "2 books for Jo")
	for invalid in ([?]string{"{", "}", "{missing}", "{n, plural, one {one}}", "{n, select, other {x}"}) {
		_, valid := format_message("en", invalid, {{"n","1"}})
		testing.expect(t, !valid)
	}
}

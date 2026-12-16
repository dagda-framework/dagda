#+test
package i18n

import "core:testing"
import "core:strings"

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

// All finite CLDR 47 @integer and @decimal samples, with inclusive ranges
// expanded at their original precision.
@(test)
cldr_cardinal_samples :: proc(t: ^testing.T) {
	for row in ([?][3]string{
		{"en", "one", "1"},
		{"en", "other", "0 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 100 1000 10000 100000 1000000 0.0 0.1 0.2 0.3 0.4 0.5 0.6 0.7 0.8 0.9 1.0 1.1 1.2 1.3 1.4 1.5 10.0 100.0 1000.0 10000.0 100000.0 1000000.0"},
		{"de", "one", "1"},
		{"de", "other", "0 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 100 1000 10000 100000 1000000 0.0 0.1 0.2 0.3 0.4 0.5 0.6 0.7 0.8 0.9 1.0 1.1 1.2 1.3 1.4 1.5 10.0 100.0 1000.0 10000.0 100000.0 1000000.0"},
		{"ar", "zero", "0 0.0 0.00 0.000 0.0000"},
		{"ar", "one", "1 1.0 1.00 1.000 1.0000"},
		{"ar", "two", "2 2.0 2.00 2.000 2.0000"},
		{"ar", "few", "3 4 5 6 7 8 9 10 103 104 105 106 107 108 109 110 1003 3.0 4.0 5.0 6.0 7.0 8.0 9.0 10.0 103.0 1003.0"},
		{"ar", "many", "11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 111 1011 11.0 12.0 13.0 14.0 15.0 16.0 17.0 18.0 111.0 1011.0"},
		{"ar", "other", "100 101 102 200 201 202 300 301 302 400 401 402 500 501 502 600 1000 10000 100000 1000000 0.1 0.2 0.3 0.4 0.5 0.6 0.7 0.8 0.9 1.1 1.2 1.3 1.4 1.5 1.6 1.7 10.1 100.0 1000.0 10000.0 100000.0 1000000.0"},
		{"ja", "other", "0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 100 1000 10000 100000 1000000 0.0 0.1 0.2 0.3 0.4 0.5 0.6 0.7 0.8 0.9 1.0 1.1 1.2 1.3 1.4 1.5 10.0 100.0 1000.0 10000.0 100000.0 1000000.0"},
	}) {
		for n in strings.split(row[2], " ", context.temp_allocator) {
			testing.expect_value(t, plural(row[0], n), row[1])
		}
	}
}

@(test)
explicit_plural_selectors :: proc(t: ^testing.T) {
	for row in ([?][2]string{{"0","No books"},{"-0.00","No books"},{"1.00","Exactly one"},{"-1","One"},{"2","Other"}}) {
		msg := "{n, plural, =0 {No books} one {One} other {Other} =1 {Exactly one}}"
		text, ok := format_message("en", msg, {{"n", row[0]}})
		testing.expect(t, ok)
		testing.expect_value(t, text, row[1])
	}
}

@(test)
locale_direction :: proc(t: ^testing.T) {
	for tag in ([?]string{"ar", "HE-il", "fa", "ur", "ps", "sd", "ug", "yi", "dv", "ckb",
	                      "az-Arab-IR", "en_Hebr", "und-Thaa", "und-Syrc", "und-Nkoo"}) {
		testing.expect(t, is_rtl(tag))
	}
	for tag in ([?]string{"ja", "az-Latn", "en-x-arab", "ar-Latn"}) { testing.expect(t, !is_rtl(tag)) }
	testing.expect(t, is_rtl("iw") && is_rtl("iw-IL") && is_rtl("pa-Arab"))
}

@(test)
unavailable_cldr_falls_back_to_english :: proc(t: ^testing.T) {
	testing.expect_value(t, plural("fr", "1.5"), "other")
	testing.expect_value(t, format_number("fr", "1234.5"), "1,234.5")
	testing.expect_value(t, format_date("fr", 2026, 4, 5), "4/5/26")
}

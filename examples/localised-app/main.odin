package main

import "core:fmt"
import "core:os"
import "core:mem/virtual"
import "dagda:dagda"
import "dagda:dagda/i18n"
import "dagda:dagda/sdlhost"

Language :: struct { id: dagda.Object_Id, role, tag, name, json: string }
languages :: [?]Language{
	{10, "language.en", "en", "English", #load("locales/en.json", string)},
	{11, "language.de", "de", "Deutsch", #load("locales/de.json", string)},
	{12, "language.ar", "ar", "العربية", #load("locales/ar.json", string)},
	{13, "language.ja", "ja", "日本語", #load("locales/ja.json", string)},
}

when ODIN_OS == .Darwin {
	clock_fonts := [?]sdlhost.Font_Family{{name = "Clock", regular = "/System/Library/Fonts/HelveticaNeue.ttc"}}
	clock_labels := [?]sdlhost.Text_Family_Entry{{id = 6, family = "Clock"}}
}

Library :: struct {
	bundle: i18n.Bundle,
	locale: string,
	count: int,
	elements: [12]dagda.Canvas_Element,
	frame_text: virtual.Arena,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	app := (^Library)(data)
	virtual.arena_free_all(&app.frame_text)
	context.temp_allocator = virtual.arena_allocator(&app.frame_text)
	tag := app.locale
	args := [?]i18n.Arg{{"count", fmt.tprintf("%d", app.count)}}
	// The app owns the frame arena until this builder runs again.
	rows := [?]struct { id: dagda.Object_Id, role, value: string }{
		{1, "reading.title", i18n.tr(&app.bundle, tag, i18n.key("reading.title"))},
		{2, "reading.count", i18n.tr(&app.bundle, tag, i18n.key("reading.count"), args[:])},
		{3, "reading.number", i18n.format_number(tag, "12345.67")},
		{4, "reading.percent", i18n.format_number(tag, "0.75", percent = true)},
		{5, "reading.date", i18n.format_date(tag, 2026, 12, 16)},
		{6, "reading.time", i18n.format_time(tag, 16, 5)},
		{7, "reading.relative", i18n.format_relative(tag, -3, .Minute)},
		{8, "reading.add", i18n.tr(&app.bundle, tag, i18n.key("reading.add"))},
	}
	nodes: [9]dagda.Layout_Node
	for row, i in rows {
		app.elements[i] = {info = {id = row.id, role = row.role}, text = row.value, kind = row.id == 8 ? .Button : .Label}
		nodes[i] = dagda.layout_element(i)
	}
	buttons: [len(languages)]dagda.Layout_Node
	for lang, i in languages {
		app.elements[8+i] = {info = {id = lang.id, role = lang.role}, text = lang.name, kind = .Button}
		buttons[i] = dagda.layout_element(8+i)
	}
	nodes[8] = dagda.layout_row(buttons[:], gap = 8)
	size, ok := sdlhost.current_viewport()
	view := dagda.Canvas{size = ok ? size : dagda.Size{580, 570}, elements = app.elements[:]}
	root := dagda.layout_column(nodes[:], gap = 6, padding = dagda.layout_padding_all(16),
	                            direction = i18n.is_rtl(tag) ? .RTL : .LTR)
	_ = sdlhost.layout_canvas(&view, root)
	return view
}

set_locale :: proc(data: rawptr, tag: string) -> bool {
	app := (^Library)(data)
	resolved := i18n.choose(&app.bundle, {tag})
	// choose uses the source language when there is no match.
	app.locale = resolved
	return true
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate { return false }
	app := (^Library)(data)
	if id == 8 { app.count += 1; return true }
	for lang in languages { if id == lang.id { return set_locale(data, lang.tag) } }
	return false
}

main :: proc() {
	app := Library{count = 1, bundle = {source = "en", development = ODIN_DEBUG}}
	defer i18n.destroy(&app.bundle)
	if virtual.arena_init_growing(&app.frame_text) != nil { os.exit(1) }
	defer virtual.arena_destroy(&app.frame_text)
	for lang in languages {
		if !i18n.load(&app.bundle, lang.tag, lang.json) { fmt.eprintln("Invalid catalogue", lang.tag); os.exit(1) }
	}
	app.locale = i18n.choose(&app.bundle, sdlhost.preferred_languages())
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	// The English short time contains a narrow no-break space (U+202F).
	// Some default sans faces lack it, including the macOS headless font.
	app_options := sdlhost.App{title = "Dagda", width = 580, height = 570, user_data = &app,
	                     canvas = canvas, handle = handle, on_locale = set_locale}
	when ODIN_OS == .Darwin {
		app_options.font_families = clock_fonts[:]
		app_options.text_families = clock_labels[:]
	}
	code := sdlhost.run(app_options, opts)
	if code != 0 { os.exit(code) }
}

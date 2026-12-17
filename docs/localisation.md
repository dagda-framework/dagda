# Localisation

`dagda/i18n` loads catalogues and formats messages independently of the window host.
The reading-list example embeds four JSON files, chooses a language at startup and
lets the user switch languages while preserving the book count.

## Load catalogues and choose a language

Use one UTF-8 JSON object per locale. Keys are stable message IDs and values are
strings. Keep the source strings in a catalogue as well.

```json
{
  "reading.title": "Reading list",
  "reading.count": "{count, plural, one {# book} other {# books}}"
}
```

```odin
bundle := i18n.Bundle{source = "en", development = ODIN_DEBUG}
defer i18n.destroy(&bundle)
if !i18n.load(&bundle, "en", #load("locales/en.json", string)) { return }
// Load the other catalogues in the same way.
tag := i18n.choose(&bundle, sdlhost.preferred_languages())
label := i18n.tr(&bundle, tag, i18n.key("reading.count"), {{"count", "3"}})
```

`load` also accepts JSON text read at runtime. It copies the data and rejects a
duplicate locale, invalid JSON or a non-string value. Keep the bundle and its
source tag alive through the run. Use the same allocator when loading, looking
up and destroying the bundle.

The host reads SDL3's ordered preferred locales and combines each language
and country into a tag. On Linux it also checks `LC_ALL` and `LC_MESSAGES`
before SDL's `LANG` and `LANGUAGE` preferences. An explicit argument to
`preferred_languages("de-AT")` takes precedence over `DAGDA_LOCALE`, which
takes precedence over the platform. An override can contain a colon-separated
preference list. The returned list uses the temporary allocator.

`choose` tries each preference and its parent tags, in order. It ignores case,
accepts POSIX underscores and removes encoding and modifier suffixes.
`de_AT.UTF-8` tries `de-at` and then `de`. Each key lookup also searches
the selected tag's parents, then the source catalogue. The selected message's
language controls its grammar. With `development = true`, the bundle logs a
source fallback once per locale and key. An ID absent even from the source
catalogue displays as the ID itself.

## Messages and formats

- `{name}` substitutes a named string verbatim.
- `{count, plural, one {# book} other {# books}}` chooses a cardinal category.
  An exact numeric arm such as `=0 {No books}` takes priority over the category,
  regardless of arm order or trailing zeros. Inside the selected arm, `#` is the formatted number. Decimal arguments are
  strings so English `1` and `1.0` retain different plural categories.
- `{status, select, ready {Ready, {name}} other {Waiting}}` matches an
  argument by exact string. Both forms require an `other` arm, support nested
  messages and reserve braces for placeholders. `format_message` returns
  success separately. `tr` displays the catalogue pattern if formatting fails.

`format_number(tag, "-1234.50")` groups the integer digits and preserves the
supplied decimal precision. Pass `percent = true` for a ratio such as
`"0.125"`. Values use ASCII decimal notation without exponents.
`format_date(tag, year, month, day)` and `format_time(tag, hour, minute)`
take valid local Gregorian components and use the CLDR short patterns.
`format_relative(tag, -3, .Minute)` formats a signed offset in seconds,
minutes, hours, days, weeks, months or years. Zero uses the future pattern.

Regional catalogues inherit formatting from the base language. The shipped CLDR
tables cover en, de, ar and ja. Other languages use English plural rules and
formats. Debug builds print a warning on the first such fallback per process.
Base Arabic uses CLDR 47's default Latin numbering system. Formatting results
use `context.temp_allocator` or borrow their input. For canvas and view text,
point that allocator at an app-owned frame arena and reset it at the next
rebuild, as in the example.

## Switch a running window or capture the first frame

Read `sdlhost.system_appearance().locale` on the first build, and update the
selected catalogue from `App.on_appearance` on subsequent changes. Store the
tag returned by `choose`, which borrows from the bundle. An optional
`App.supports_locale` predicate lets the host select the first supported
platform preference. When none match, appearance reports the first preference
and the app can display its source catalogue. Language buttons call
`sdlhost.set_locale(tag)` from their activation handler. Set the root layout
container's `direction` to `.RTL` when `i18n.is_rtl(tag)`, or `.LTR`
otherwise. Child containers inherit the direction.

```sh
./scripts/odin.sh build examples/localised-app -collection:dagda=. -out:build/localised-app
SDL_VIDEODRIVER=dummy DAGDA_LOCALE=ja build/localised-app --snap build/ja.png --tree build/ja.json
# Against a running example started with --socket "$SOCK"
build/dagda-client "$SOCK" prefer --locale ar
build/dagda-client "$SOCK" appearance
build/dagda-client "$SOCK" inspect reading.count
```

The per-window `prefer` operation requires mutate access. A rejected tag returns
`Unsupported_Locale` and preserves all current preferences. Resetting preferences
restores the platform or environment selection.

## Check catalogues in CI

Mark each source ID with `i18n.key("reading.title")`. The extractor scans
Odin files under the app directory for those calls, including multiline calls,
and skips comments and literals. IDs may contain ASCII letters, digits,
periods, hyphens and underscores. Use literal IDs and the unaliased package name `i18n` at every call site.

```sh
python3 scripts/dagda-package.py i18n extract examples/localised-app
python3 scripts/dagda-package.py i18n check examples/localised-app
```

Extraction prints sorted unique IDs, one per line. The check reports missing
and unused keys. Code and translation keys absent from the source are errors.
Missing translations warn by default and fail with `--strict`. Unused source
keys warn. Malformed catalogues fail in both modes.
The defaults are `APP/locales` and source language `en`. Override them with
`--locales DIR` and `--source TAG`.

## Update the CLDR subset

Unpack version 47.0.0 of the Unicode npm packages `cldr-core`,
`cldr-numbers-full` and `cldr-dates-full` into sibling directories named
`core`, `numbers-full` and `dates-full`, stripping the npm `package/` prefix.
Run `python3 scripts/gen_cldr_tables.py PARENT_DIR` and commit the generated
Odin tables. To add a language, extend `LOCALES`, implement any additional
rule operands, number systems, grouping, date tokens or layout direction it
needs, and add CLDR samples to the tests. The generator checks the supported
rule syntax and patterns. Distribution notices include the CLDR version and
Unicode License v3 in `LICENSES/CLDR.txt`.

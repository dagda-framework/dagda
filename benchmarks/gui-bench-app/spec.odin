package main

// The shared spec of gui-bench (apps/shared/dashboard.rs at zortax/gui-bench
// 09e4a1f), mirrored in Odin: geometry in logical pixels at scale 1, colors
// as 0xrrggbb, and the functions that give every text and number. Names
// follow the spec's constants so the two can be compared line by line.

import "core:fmt"
import "core:slice"
import "core:strings"
import "dagda:dagda"

WINDOW_W :: f32(1280)
WINDOW_H :: f32(800)

// ---- Geometry --------------------------------------------------------------

SIDEBAR_WIDTH   :: f32(240)
TOPBAR_HEIGHT   :: f32(64)
CONTENT_PADDING :: f32(24)
GAP             :: f32(16)
CARD_RADIUS     :: f32(12)
CARD_PADDING    :: f32(20)

LOGO_SIZE   :: f32(28)
LOGO_RADIUS :: f32(8)
NAV_X       :: f32(12)
NAV_WIDTH   :: f32(216)
NAV_TOP     :: f32(80)
NAV_HEIGHT  :: f32(40)
NAV_STRIDE  :: f32(44)
NAV_RADIUS  :: f32(8)
NAV_ICON    :: f32(16)
BADGE_ITEM  :: 6
BADGE_COUNT :: "3"
USER_RULE_Y :: f32(720)
USER_AVATAR :: f32(32)

TOPBAR_TITLE_X  :: f32(264)
SEARCH_X        :: f32(676)
SEARCH_WIDTH    :: f32(280)
CONTROL_HEIGHT  :: f32(36)
EXPORT_X        :: f32(1100)
EXPORT_WIDTH    :: f32(96)
TOPBAR_AVATAR_X :: f32(1220)

KPI_COUNT       :: 4
KPI_HEIGHT      :: f32(112)
SPARK_BARS      :: 12
SPARK_BAR_WIDTH :: f32(6)
SPARK_STEP      :: f32(9)

ROW2_HEIGHT   :: f32(320)
FILTERS_WIDTH :: f32(336)

SEGMENT_WIDTH  :: f32(64)
SEGMENT_HEIGHT :: f32(28)
PLOT_TOP       :: f32(288) // window y before any scroll
PLOT_BOTTOM    :: f32(516)
CHART_BARS     :: 24
CHART_SLOT     :: f32(25)
GRID_LINES     :: [4]f32{300, 354, 408, 462}

CHECK_TOP     :: f32(272)
CHECK_STRIDE  :: f32(32)
CHECK_SIZE    :: f32(18)
COMPARE_Y     :: f32(412)
SWITCH_WIDTH  :: f32(40)
SWITCH_HEIGHT :: f32(22)
BUTTONS_Y     :: f32(480)
BUTTON_WIDTH  :: f32(100)

TABLE_TOP           :: f32(552)
TABLE_HEADER_HEIGHT :: f32(44)
ORDER_ROW_HEIGHT    :: f32(52)
COL_ORDER           :: f32(24)
COL_CUSTOMER        :: f32(140)
COL_STATUS          :: f32(440)
COL_PROGRESS        :: f32(600)
PROGRESS_WIDTH      :: f32(120)
PROGRESS_HEIGHT     :: f32(6)
AVATAR              :: f32(28)
COLUMNS             :: [5]string{"ORDER", "CUSTOMER", "STATUS", "PROGRESS", "AMOUNT"}
SORT_WIDTH          :: f32(120)

LIVE_X             :: f32(976)
LIVE_Y             :: f32(21)
LIVE_INTERVAL_MS   :: 100
SPINNER_X          :: f32(1040)
SPINNER_SIZE       :: f32(24)
SPINNER_RADIUS     :: f32(6)
SPINNER_PERIOD_MS  :: 1000

MENU_Y           :: f32(54)
MENU_WIDTH       :: f32(160)
MENU_PADDING     :: f32(4)
MENU_ITEM_HEIGHT :: f32(36)

MESSAGE_GAP       :: f32(12)
MESSAGE_PAD_DOWN  :: f32(16)
MESSAGE_PAD_SIDE  :: f32(20)
MESSAGE_AVATAR    :: f32(36)
MESSAGE_TEXT_X    :: f32(68)
MESSAGE_LINE      :: f32(20)

EMPTY_TOP :: f32(72)

LIST_ROWS_TOP :: f32(44)

FONT_SIZE  :: f32(14)
TITLE_FONT :: f32(16)

// ---- Colors ----------------------------------------------------------------

PAGE_BG :: 0xf3f4f6
CARD_BG :: 0xffffff
TEXT    :: 0x111827
MUTED   :: 0x6b7280
RULE    :: 0xe5e7eb
SHADOW  :: 0x111827

SIDEBAR_BG      :: 0x111827
SIDEBAR_TEXT    :: 0xd1d5db
SIDEBAR_MUTED   :: 0x9ca3af
SIDEBAR_RULE    :: 0x1f2937
NAV_ACTIVE      :: 0x1f2937
NAV_HOVER       :: 0x374151
NAV_ICON_COLOR  :: 0x4b5563
NAV_ICON_ACTIVE :: 0x818cf8
LOGO            :: 0x6366f1
BADGE_BG        :: 0xef4444

TOPBAR_BG        :: 0xffffff
INPUT_BG         :: 0xf9fafb
INPUT_BORDER     :: 0xd1d5db
PRIMARY          :: 0x4f46e5
PRIMARY_TEXT     :: 0xffffff
SECONDARY_BG     :: 0xffffff
SECONDARY_BORDER :: 0xd1d5db
USER_COLOR       :: 0xf59e0b

SPARK     :: 0xc7d2fe
UP_BG     :: 0xdcfce7
UP_TEXT   :: 0x166534
DOWN_BG   :: 0xfee2e2
DOWN_TEXT :: 0x991b1b

SEGMENT_TRACK :: 0xf3f4f6
GRID          :: 0xeef0f3
BAR           :: 0x6366f1
BAR_PREVIOUS  :: 0xc7d2fe
SWITCH_OFF    :: 0xd1d5db

TABLE_HEADER_BG :: 0xf9fafb
ROW_RULE        :: 0xf3f4f6
ROW_HOVER       :: 0xeef2ff
TRACK           :: 0xe5e7eb
MENU_HOVER      :: 0xf3f4f6

AVATAR_COLORS :: [8]u32{0xf87171, 0xfb923c, 0xfbbf24, 0x34d399, 0x22d3ee, 0x60a5fa, 0xa78bfa, 0xf472b6}

rgb :: proc(hex: u32) -> dagda.Color {
	return {u8(hex >> 16), u8(hex >> 8), u8(hex), 255}
}

// The shadow of every card: offset (0, 4), blur 12, SHADOW at 10 % alpha.
SHADOW_CARD :: dagda.Shadow{offset = {0, 4}, blur = 12, color = {0x11, 0x18, 0x27, 26}}
// The shadow of the primary buttons and the switch knob: (0, 1), blur 3, 25 %.
SHADOW_SMALL :: dagda.Shadow{offset = {0, 1}, blur = 3, color = {0x11, 0x18, 0x27, 64}}

// ---- Texts and data --------------------------------------------------------

APP_NAME           :: "Acme Analytics"
USER_NAME          :: "Ada Lovelace"
USER_ROLE          :: "Admin"
USER_INITIALS      :: "AL"
SEARCH_PLACEHOLDER :: "Search customers"
EXPORT_LABEL       :: "Export"
CHART_TITLE        :: "Revenue"
FILTERS_TITLE      :: "Filters"
COMPARE_LABEL      :: "Compare to previous period"
RESET_LABEL        :: "Reset"
APPLY_LABEL        :: "Apply"
EMPTY_LABEL        :: "Nothing here yet"

MENU_ITEMS :: [3]string{"Export CSV", "Export PDF", "Print"}

Page :: enum {
	Overview,
	Messages,
	Empty,
}

MESSAGES_ITEM :: BADGE_ITEM

page_of :: proc(item: int) -> Page {
	switch item {
	case 0:             return .Overview
	case MESSAGES_ITEM: return .Messages
	}
	return .Empty
}

NAV_ITEMS :: [9]string{"Overview", "Orders", "Customers", "Products", "Analytics", "Reports", "Messages", "Settings", "Help"}

SEGMENTS :: [3]string{"Day", "Week", "Month"}

Kpi :: struct {
	label: string,
	value: string,
	delta: string,
	up:    bool,
	spark: [SPARK_BARS]f32,
}

KPIS :: [KPI_COUNT]Kpi{
	{"Total revenue", "$84,254", "+12.4%", true, {14, 18, 16, 22, 20, 26, 24, 30, 28, 34, 38, 44}},
	{"Active users", "2,431", "+4.1%", true, {20, 22, 18, 24, 26, 22, 28, 30, 26, 32, 30, 34}},
	{"Conversion", "3.28%", "-0.6%", false, {36, 34, 38, 30, 32, 28, 30, 24, 26, 22, 20, 18}},
	{"Avg. order", "$94.12", "+1.9%", true, {24, 26, 22, 28, 24, 30, 28, 26, 32, 30, 34, 32}},
}

// thousands writes value with a comma between every three digits.
thousands :: proc(buf: []u8, value: u64) -> string {
	digits: [24]u8
	n := 0
	v := value
	for {
		digits[n] = u8('0' + v % 10)
		n += 1
		v /= 10
		if v == 0 {
			break
		}
	}
	out := 0
	for i := n - 1; i >= 0; i -= 1 {
		buf[out] = digits[i]
		out += 1
		if i > 0 && i % 3 == 0 {
			buf[out] = ','
			out += 1
		}
	}
	return string(buf[:out])
}

// kpi_value writes the value text of metric card k at live tick tick into buf.
kpi_value :: proc(buf: []u8, k: int, tick: u64) -> string {
	kpis := KPIS
	if tick == 0 {
		return kpis[k].value
	}
	step := (tick * 37 + u64(k) * 11) % 97
	num: [24]u8
	switch k {
	case 0: return fmt.bprintf(buf, "$%s", thousands(num[:], 84_000 + step * 13))
	case 1: return fmt.bprintf(buf, "%s", thousands(num[:], 2_400 + step))
	case 2: return fmt.bprintf(buf, "3.%02d%%", step)
	}
	return fmt.bprintf(buf, "$%d.%02d", 90 + step % 9, step)
}

// bar_height is the height of chart bar i of series series: 40..216.
bar_height :: proc(series, i: int) -> f32 {
	wave := [12]int{0, 22, 48, 70, 88, 96, 90, 74, 52, 30, 12, 4}
	base := f32(wave[(i + series * 3) % len(wave)])
	jitter := f32((i * 37 + series * 53) % 41)
	return 40 + base + jitter + 20 * f32(series)
}

// previous_height is the height of bar i of the previous period.
previous_height :: proc(series, i: int) -> f32 {
	h := bar_height(series, (i + 5) % CHART_BARS) * 0.8
	return f32(int(h + 0.5))
}

Status :: enum {
	Paid,
	Refunded,
	Shipped,
	Pending,
}

// The statuses in the order of the filter checkboxes.
STATUS_ALL :: [4]Status{.Paid, .Pending, .Shipped, .Refunded}

status_label :: proc(s: Status) -> string {
	switch s {
	case .Paid:     return "Paid"
	case .Refunded: return "Refunded"
	case .Shipped:  return "Shipped"
	case .Pending:  return "Pending"
	}
	return ""
}

status_colors :: proc(s: Status) -> (bg, fg: u32) {
	switch s {
	case .Paid:     return 0xdcfce7, 0x166534
	case .Refunded: return 0xfee2e2, 0x991b1b
	case .Shipped:  return 0xdbeafe, 0x1e40af
	case .Pending:  return 0xfef3c7, 0x92400e
	}
	return 0, 0
}

filter_row :: proc(s: Status) -> int {
	all := STATUS_ALL
	for v, i in all {
		if v == s {
			return i
		}
	}
	return 0
}

FIRST_NAMES :: [16]string{"Olivia", "Liam", "Emma", "Noah", "Ava", "Elias", "Mia", "Lucas", "Sofia", "Mateo", "Clara", "Jonas", "Lea", "Felix", "Hanna", "Theo"}
LAST_NAMES :: [13]string{"Schmidt", "Garcia", "Nguyen", "Okafor", "Rossi", "Kowalski", "Silva", "Tanaka", "Dubois", "Moreau", "Larsen", "Novak", "Petrov"}

// Order is one order of the table, with the texts it shows.
Order :: struct {
	number:   u32,
	first:    string, // the customer's first and last names, static strings
	last:     string,
	avatar:   u32,
	status:   Status,
	progress: u32,
	cents:    u64,
}

order_of :: proc(i: int) -> Order {
	first_names := FIRST_NAMES
	last_names := LAST_NAMES
	statuses := [4]Status{.Paid, .Refunded, .Shipped, .Pending}
	colors := AVATAR_COLORS
	return {
		number   = 10200 + u32(i),
		first    = first_names[(i * 7) % len(first_names)],
		last     = last_names[(i * 5 + i / 3) % len(last_names)],
		avatar   = colors[(i * 5) % len(colors)],
		status   = statuses[i % 4],
		progress = u32((i * 37) % 101),
		cents    = cents_of(i),
	}
}

cents_of :: proc(i: int) -> u64 {
	return (u64(i) * 7919) % 500_000 + 1_000
}

// Order_Texts holds the strings of one shown order row.
Order_Texts :: struct {
	number:   string,
	customer: string,
	initials: string,
	amount:   string,
}

// order_texts formats the texts of o into buf (at least 96 bytes).
order_texts :: proc(buf: []u8, o: Order) -> Order_Texts {
	t: Order_Texts
	n := 0
	t.number = fmt.bprintf(buf[n:], "#%d", o.number)
	n += len(t.number)
	t.customer = fmt.bprintf(buf[n:], "%s %s", o.first, o.last)
	n += len(t.customer)
	t.initials = fmt.bprintf(buf[n:], "%c%c", o.first[0], o.last[0])
	n += len(t.initials)
	digits: [24]u8
	t.amount = fmt.bprintf(buf[n:], "$%s.%02d", thousands(digits[:], o.cents / 100), o.cents % 100)
	return t
}

// list_order returns the order indices of the rows: by amount, largest first,
// when sorted (a stable sort), and 0..count otherwise.
list_order :: proc(out: []u32, sorted: bool) {
	for i in 0 ..< len(out) {
		out[i] = u32(i)
	}
	if sorted {
		slice.stable_sort_by(out, proc(a, b: u32) -> bool {
			return cents_of(int(a)) > cents_of(int(b))
		})
	}
}

// visible reports whether order o (customer name lowered in lower) passes the
// status filter and the search text, compared without regard to case.
visible :: proc(o: Order, lower: string, shown: [4]bool, search_lower: string) -> bool {
	if !shown[filter_row(o.status)] {
		return false
	}
	return len(search_lower) == 0 || strings.contains(lower, search_lower)
}

SENTENCES :: [12]string{
	"The export for last quarter is ready and I attached the summary to the ticket.",
	"Could you take another look at the numbers for the northern region before the call?",
	"We shipped the fix this morning.",
	"Refunds are up a little this week, mostly from one campaign that ran with the wrong price.",
	"Thanks, that works for me.",
	"I moved the review to Thursday so that everyone from the warehouse team can join us.",
	"The new dashboard loads much faster on the old laptops, which the support team noticed at once.",
	"Please confirm the address.",
	"Two orders are still waiting for the customs papers and should go out early next week.",
	"Let me know if anything is missing.",
	"Conversion went down after the redesign of the checkout, so we are testing the old layout again.",
	"Great work on the launch!",
}

Message :: struct {
	author:   string,
	initials: string,
	avatar:   u32,
	time:     string,
	body:     string,
}

// message_of returns message i of the feed; its strings are allocated.
message_of :: proc(i: int) -> Message {
	first_names := FIRST_NAMES
	last_names := LAST_NAMES
	sentences := SENTENCES
	colors := AVATAR_COLORS
	first := first_names[(i * 3 + 1) % len(first_names)]
	last := last_names[(i * 7 + 2) % len(last_names)]
	b := strings.builder_make()
	for k in 0 ..= i % 3 {
		if k > 0 {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, sentences[(i * 5 + k * 7) % len(sentences)])
	}
	return {
		author   = fmt.aprintf("%s %s", first, last),
		initials = fmt.aprintf("%c%c", first[0], last[0]),
		avatar   = colors[(i * 3) % len(colors)],
		time     = fmt.aprintf("%02d:%02d", 8 + (i / 6) % 10, (i * 7) % 60),
		body     = strings.to_string(b),
	}
}

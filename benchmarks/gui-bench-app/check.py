#!/usr/bin/env python3
"""Headless check of dagda-bench against the gui-bench spec.

Runs the app with the dummy video driver, reads the pixels the gui-bench
runner's layout check reads (runner/src/dashboard.rs), and drives every probe
of the suite through the local driver: real pointer moves, clicks and keys
(the driver's `input` op), then `inspect` and `capture` to see the result.

    python3 benchmarks/gui-bench-app/check.py [--rows N] [--out DIR]

Build build/dagda-bench and build/dagda-client first (see README.md). Exits 1
when a check fails.
"""

import argparse, json, os, shutil, struct, subprocess, sys, tempfile, time, zlib

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BENCH = os.path.join(ROOT, 'build', 'dagda-bench')
CLIENT = os.path.join(ROOT, 'build', 'dagda-client')
TOLERANCE = 6  # the runner's LAYOUT_TOLERANCE
failures = []


def load_png(path):
    data = open(path, 'rb').read()
    pos, idat, w, h, ct = 8, b'', 0, 0, 6
    while pos < len(data):
        n, = struct.unpack('>I', data[pos:pos + 4])
        kind, chunk = data[pos + 4:pos + 8], data[pos + 8:pos + 8 + n]
        pos += 12 + n
        if kind == b'IHDR':
            w, h, _, ct = struct.unpack('>IIBB', chunk[:10])
        elif kind == b'IDAT':
            idat += chunk
    raw, bpp = zlib.decompress(idat), {6: 4, 2: 3}[ct]
    stride, out, prev, i = w * bpp, bytearray(), bytearray(w * bpp), 0
    for _ in range(h):
        f, line = raw[i], bytearray(raw[i + 1:i + 1 + stride])
        i += 1 + stride
        for x in range(stride):
            a = line[x - bpp] if x >= bpp else 0
            b, c = prev[x], (prev[x - bpp] if x >= bpp else 0)
            if f == 1: line[x] = (line[x] + a) & 255
            elif f == 2: line[x] = (line[x] + b) & 255
            elif f == 3: line[x] = (line[x] + (a + b) // 2) & 255
            elif f == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        out += line
        prev = line
    return w, bpp, out


def pixel(img, x, y):
    w, bpp, px = img
    o = (y * w + x) * bpp
    return px[o], px[o + 1], px[o + 2]


def check_pixels(img, points, label):
    bad = []
    for x, y, want in points:
        got = pixel(img, x, y)
        exp = ((want >> 16) & 255, (want >> 8) & 255, want & 255)
        if any(abs(got[i] - exp[i]) > TOLERANCE for i in range(3)):
            bad.append('(%d, %d) is #%02x%02x%02x, not #%06x' % (x, y, *got, want))
    report(not bad, label, '; '.join(bad))


def report(ok, label, detail=''):
    print(('PASS ' if ok else 'FAIL ') + label + (': ' + detail if detail else ''))
    if not ok:
        failures.append(label)


# The layout checks of the gui-bench runner (runner/src/dashboard.rs).
APP_CHECKS = [(120, 600, 0x111827), (600, 10, 0xffffff), (252, 400, 0xf3f4f6), (700, 104, 0xffffff),
              (500, 250, 0xffffff), (1100, 574, 0xf9fafb), (1060, 674, 0xffffff), (200, 232, 0x111827),
              (200, 100, 0x1f2937)]
LIST_CHECKS = [(1100, 22, 0xf9fafb), (560, 70, 0xffffff), (560, 122, 0xffffff), (560, 95, 0xf3f4f6)]


class App:
    def __init__(self, scenario, rows, out):
        self.dir = tempfile.mkdtemp(prefix='dagda-bench.', dir='/tmp')
        self.sock = os.path.join(self.dir, 'app.sock')
        self.out = out
        env = dict(os.environ, SDL_VIDEODRIVER='dummy')
        self.proc = subprocess.Popen([BENCH, '--scenario', scenario, '--rows', str(rows), '--socket', self.sock],
                                     env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(1000):
            if os.path.exists(self.sock):
                break
            time.sleep(0.01)

    def client(self, *args):
        return subprocess.run([CLIENT, self.sock, *args], capture_output=True, text=True).stdout.strip()

    def raw(self, obj):
        return json.loads(self.client('raw', json.dumps(obj)))

    def input(self, **kw):
        seq = self.raw(dict(op='input', **kw)).get('seq', 0)
        for _ in range(2000):
            if self.raw({'op': 'about'}).get('input_done', 0) >= seq:
                break
            time.sleep(0.005)

    def inspect(self, role):
        return json.loads(self.client('inspect', role)).get('elements', [])

    def texts(self, role, n=3):
        return [e.get('text') for e in self.inspect(role)][:n]

    def shot(self, name):
        path = os.path.join(self.out, name + '.png')
        self.client('capture', '--out', path)
        return load_png(path)

    def close(self):
        self.proc.terminate()
        self.proc.wait(timeout=10)
        shutil.rmtree(self.dir, ignore_errors=True)


def nav(i):
    return 120, 80 + 44 * i + 20


def check_app(rows, out):
    a = App('app', rows, out)
    try:
        check_pixels(a.shot('app'), APP_CHECKS, 'app layout check')
        a.input(kind='move', x=nav(5)[0], y=nav(5)[1])
        a.input(kind='move', x=nav(3)[0], y=nav(3)[1])
        check_pixels(a.shot('hover-nav'), [(200, 232, 0x374151), (200, 276, 0x111827)], 'hover-nav: item 3 takes NAV_HOVER')
        a.input(kind='move', x=760, y=596 + 3 * 52 + 26)
        a.input(kind='move', x=760, y=596 + 52 + 26)
        check_pixels(a.shot('hover-row'), [(1060, 674, 0xeef2ff), (1060, 622, 0xffffff), (200, 232, 0x111827)], 'hover-row: row 1 takes ROW_HOVER')
        a.input(kind='move', x=500, y=32)
        a.input(kind='click', x=1216, y=426)
        n = len(a.inspect('chart.bar.previous'))
        check_pixels(a.shot('compare'), [(1206, 426, 0x4f46e5)], 'click-compare: switch on')
        a.input(kind='click', x=1216, y=426)
        report(n == 24 and not a.inspect('chart.bar.previous'), 'click-compare: previous bars shown then hidden', str(n))
        before = a.texts('orders.customer')
        a.input(kind='click', x=949, y=384)
        after = a.texts('orders.customer')
        a.input(kind='click', x=949, y=384)
        report(after[1] == before[2] and a.texts('orders.customer') == before, 'click-filter: Refunded hides row 1', '%s -> %s' % (before, after))
        a.input(kind='click', x=264 + 848 + 90, y=552 + 22)
        sorted_amounts, toggle = a.texts('orders.amount'), a.inspect('orders.sort')[0].get('toggle')
        a.input(kind='click', x=264 + 848 + 90, y=552 + 22)
        report(sorted_amounts[0] != '$10.00' and toggle == 'on' and a.texts('orders.amount')[0] == '$10.00', 'click-sort: largest amount first, then data order', str(sorted_amounts))
        a.input(kind='click', x=1148, y=32)
        pop = a.raw({'op': 'popover'})
        img = a.shot('menu')
        report(pop.get('open') and pop.get('bounds') == {'x': 1100, 'y': 54, 'width': 160, 'height': 116}, 'click-menu: menu at x 1100..1260 from y 54', json.dumps(pop.get('bounds')))
        a.input(kind='move', x=1250, y=112)
        check_pixels(a.shot('menu-hover'), [(1250, 112, 0xf3f4f6), (1250, 76, 0xffffff)], 'menu: item under the pointer takes MENU_HOVER')
        a.input(kind='move', x=500, y=32)
        a.input(kind='click', x=1148, y=32)
        report(not a.raw({'op': 'popover'}).get('open'), 'click-menu: second click closes it')
        a.input(kind='click', x=816, y=32)
        a.input(kind='text', text='z')
        hidden = len(a.inspect('orders.row'))
        a.input(kind='key', key='backspace')
        report(hidden == 0 and len(a.inspect('orders.row')) == rows, 'key-search: z hides every order, backspace shows them', str(hidden))
        a.input(kind='text', text='OLI')
        report(all(t.startswith('Olivia') for t in a.texts('orders.customer', 100)), 'search matches without regard to case')
        a.input(kind='click', x=1074, y=498)
        report(len(a.inspect('orders.row')) == rows and a.inspect('topbar.search')[0].get('text') == '', 'Reset clears the search')
        a.input(kind='move', x=500, y=32)
        a.input(kind='click', x=786, y=248)
        report([e.get('toggle') for e in a.inspect('chart.segment')] == ['off', 'on', 'off'], 'segment Week selected')
        a.input(kind='click', x=722, y=248)
        start = a.texts('kpi.value', 4)
        a.input(kind='click', x=996, y=32)
        time.sleep(0.35)
        live = a.texts('kpi.value', 4)
        spinner = a.inspect('topbar.spinner')
        a.shot('live')
        a.input(kind='click', x=996, y=32)
        report(live != start and len(spinner) == 1 and a.texts('kpi.value', 4) == start and not a.inspect('topbar.spinner'),
               'live: values tick with the spinner, startup values after', '%s -> %s' % (start, live))
        a.input(kind='click', x=nav(6)[0], y=nav(6)[1])
        a.input(kind='move', x=500, y=32)
        img = a.shot('messages')
        report(len(a.inspect('messages.card')) == rows and a.inspect('topbar.title')[0]['text'] == 'Messages', 'page-messages: one card per message')
        check_pixels(img, [(200, 100, 0x111827), (150, 364, 0x1f2937)], 'page-messages: Messages active')
        a.input(kind='click', x=816, y=32)
        a.input(kind='text', text='a')
        report(a.inspect('topbar.search')[0].get('text') == 'a', 'key-type: the search takes a key beside the messages')
        a.input(kind='key', key='backspace')
        a.input(kind='click', x=nav(3)[0], y=nav(3)[1])
        report(a.texts('content.empty') == ['Nothing here yet'], 'an empty page')
        a.input(kind='click', x=nav(0)[0], y=nav(0)[1])
        a.input(kind='move', x=500, y=32)
        check_pixels(a.shot('overview-again'), APP_CHECKS, 'page-overview: the overview again')
    finally:
        a.close()


def check_list(rows, out):
    a = App('list', rows, out)
    try:
        check_pixels(a.shot('list'), LIST_CHECKS, 'list layout check (%d rows)' % rows)
        a.input(kind='move', x=760, y=44 + 3 * 52 + 26)
        a.input(kind='move', x=760, y=44 + 52 + 26)
        check_pixels(a.shot('list-hover'), [(560, 122, 0xeef2ff), (560, 70, 0xffffff)], 'list hover-row')
        a.input(kind='move', x=500, y=22)
        a.input(kind='click', x=1280 - 24 - 30, y=22)
        top = a.texts('orders.amount', 1)
        a.input(kind='click', x=1280 - 24 - 30, y=22)
        report(top != ['$10.00'] and a.texts('orders.amount', 1) == ['$10.00'], 'list click-sort', str(top))
        built = len(a.inspect('orders.row'))
        for _ in range(10):
            a.input(kind='wheel', x=760, y=720, dx=0, dy=-10)
        time.sleep(0.8)
        first = a.texts('orders.number', 1)
        a.shot('list-scrolled')
        report(built < 40 and first != ['#10200'], 'list: only rows near the viewport exist, and they follow the scroll', '%d rows, first %s' % (built, first))
    finally:
        a.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--rows', type=int, default=30)
    ap.add_argument('--list-rows', type=int, default=1_000_000)
    ap.add_argument('--out', default=os.path.join(ROOT, 'build', 'gui-bench-check'))
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)
    check_app(args.rows, args.out)
    check_list(args.list_rows, args.out)
    print('%d failed' % len(failures) if failures else 'all passed', '- screenshots in', args.out)
    sys.exit(1 if failures else 0)


if __name__ == '__main__':
    main()

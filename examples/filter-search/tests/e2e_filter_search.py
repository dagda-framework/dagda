#!/usr/bin/env python3
"""End-to-end acceptance test for examples/filter-search (#160).

Verifies:
  1. Rapid typing over 100,000 rows through --control-stdin never blocks the
     host thread (measured via keystroke control latency and on_present frame
     gaps) and produces exact matches with stable row IDs.
  2. Out-of-order slow workers (shorter earlier queries take longer and ignore
     cancellation) never deliver or present a stale result after a newer one.
  3. Cooperative cancellation + rapid typing with debounce=0 stays responsive
     and converges on the latest query.
  4. Debounce coalesces a rapid burst of keystrokes into one pool delivery.
  5. Empty-match state, Clear button activation, and clean shutdown (exit 0).
"""
import json
import os
import re
import select
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = ROOT / "scripts" / "odin.sh"

ROW_COUNT = 100_000
CATEGORIES = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta", "theta", "omega"]
KINDS = ["ledger", "invoice", "report", "ticket", "record"]


def oracle_matches(query: str):
    q = query.lower()
    out = []
    for i in range(ROW_COUNT):
        text = f"{i:06d} {CATEGORIES[i % 8]} {KINDS[(i // 8) % 5]} #{i}"
        if not q or q in text.lower():
            out.append((i, text))
    return out


class Reader:
    def __init__(self, proc):
        self.fd = proc.stdout.fileno()
        self.buf = b""

    def line(self, timeout=15):
        deadline = time.monotonic() + timeout
        while b"\n" not in self.buf:
            left = deadline - time.monotonic()
            if left <= 0:
                raise AssertionError("timed out waiting for app stdout")
            ready, _, _ = select.select([self.fd], [], [], left)
            if not ready:
                raise AssertionError("timed out waiting for app stdout")
            chunk = os.read(self.fd, 4096)
            if not chunk:
                raise AssertionError("app closed stdout unexpectedly")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return line.decode().strip()


def cleanup(proc):
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)


class FilterApp:
    def __init__(self, app_bin, client_bin, tmp, name, env_extra=None):
        self.dir = tmp / name
        self.dir.mkdir()
        os.chmod(self.dir, 0o700)
        self.sock = self.dir / "app.sock"
        self.deliver_log = self.dir / "deliver.log"
        self.present_log = self.dir / "present.log"
        env = {
            **os.environ,
            "SDL_VIDEODRIVER": os.environ.get("SDL_VIDEODRIVER", "dummy"),
            "SDL_AUDIODRIVER": "dummy",
            "FILTER_LOG_FILE": str(self.deliver_log),
            "PRESENT_LOG_FILE": str(self.present_log),
            **(env_extra or {}),
        }
        self.proc = subprocess.Popen(
            [str(app_bin), "--socket", str(self.sock), "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
            env=env,
            cwd=ROOT,
        )
        self.reader = Reader(self.proc)
        self.client_bin = client_bin
        ready = self.reader.line()
        assert ready == f"Listening {self.sock}", f"unexpected startup line: {ready!r}"

    def control(self, cmd):
        t0 = time.monotonic()
        self.proc.stdin.write((cmd + "\n").encode())
        self.proc.stdin.flush()
        line = self.reader.line()
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        assert line.startswith("CONTROL_OK"), (cmd, line)
        return line, elapsed_ms

    def client(self, *args):
        r = subprocess.run(
            [str(self.client_bin), str(self.sock), *args],
            capture_output=True,
            text=True,
            timeout=10,
        )
        assert r.returncode == 0, (args, r.stdout, r.stderr)
        return json.loads(r.stdout)

    def inspect_role(self, role):
        return self.client("inspect", role)["elements"]

    def focus_input(self):
        el = self.inspect_role("filter.input")[0]
        b = el["bounds"]
        self.control(f"click {b['x'] + 20:.1f} {b['y'] + b['height'] / 2:.1f}")

    def type_fast(self, text):
        """Type text one character at a time through --control-stdin and return per-key latency (ms)."""
        latencies = []
        for ch in text:
            _, dt_ms = self.control(f"text {ch}")
            latencies.append(dt_ms)
        return latencies

    def wait_status_contains(self, needle, timeout=10):
        deadline = time.monotonic() + timeout
        last = ""
        while time.monotonic() < deadline:
            els = self.inspect_role("filter.status")
            if els:
                last = els[0]["text"]
                if needle in last and "Filtering..." not in last:
                    return last
            time.sleep(0.02)
        raise AssertionError(f"timed out waiting for status containing {needle!r}; last={last!r}")

    def read_deliveries(self):
        if not self.deliver_log.exists():
            return []
        out = []
        pat = re.compile(
            r'DELIVER gen=(\d+) query="([^"]*)" matches=(\d+) work_tid=(\d+) deliver_tid=(\d+) host_tid=(\d+)'
        )
        for line in self.deliver_log.read_text().splitlines():
            m = pat.match(line.strip())
            assert m, f"unparseable DELIVER line: {line!r}"
            out.append({
                "gen": int(m.group(1)),
                "query": m.group(2),
                "matches": int(m.group(3)),
                "work_tid": int(m.group(4)),
                "deliver_tid": int(m.group(5)),
                "host_tid": int(m.group(6)),
            })
        return out

    def read_presents(self):
        if not self.present_log.exists():
            return []
        out = []
        pat = re.compile(
            r'PRESENT count=(\d+) ms=(-?\d+) query="([^"]*)" result_query="([^"]*)" gen=(\d+) pending=(true|false)'
        )
        for line in self.present_log.read_text().splitlines():
            m = pat.match(line.strip())
            assert m, f"unparseable PRESENT line: {line!r}"
            out.append({
                "count": int(m.group(1)),
                "ms": int(m.group(2)),
                "query": m.group(3),
                "result_query": m.group(4),
                "gen": int(m.group(5)),
                "pending": m.group(6) == "true",
            })
        return out

    def quit(self):
        self.control("quit")
        rc = self.proc.wait(timeout=10)
        stderr = self.proc.stderr.read().decode(errors="replace")
        assert rc == 0, f"non-zero exit code {rc}; stderr={stderr}"


def assert_no_stale_results(deliveries, presents, expected_final_query):
    # Every delivery must run on host_tid, with work off host_tid, and strictly monotonic generations.
    last_gen = 0
    for d in deliveries:
        assert d["deliver_tid"] == d["host_tid"] != 0, f"deliver did not run on host thread: {d}"
        assert d["work_tid"] != 0 and d["work_tid"] != d["host_tid"], f"work ran on host thread: {d}"
        assert d["gen"] > last_gen, f"stale/non-monotonic delivery gen: {d} after {last_gen}"
        last_gen = d["gen"]
    assert deliveries, "expected at least one delivery"
    assert deliveries[-1]["query"] == expected_final_query, (
        f"final delivery query mismatch: got {deliveries[-1]['query']!r}, want {expected_final_query!r}"
    )

    # Presented frames must NEVER regress in generation or show an older result_query after a newer one.
    max_presented_gen = 0
    seen_final = False
    for p in presents:
        assert p["gen"] >= max_presented_gen, f"presented frame regressed gen: {p} < {max_presented_gen}"
        max_presented_gen = p["gen"]
        if p["result_query"] == expected_final_query and p["gen"] == deliveries[-1]["gen"]:
            seen_final = True
        elif seen_final:
            assert p["result_query"] == expected_final_query, (
                f"stale result_query appeared after final result: {p}"
            )
    assert seen_final, f"final result {expected_final_query!r} was never presented"


def max_typing_frame_gap_ms(presents, query):
    """Measure max consecutive frame gap (ms) across the first presented frame of each typed prefix."""
    first_ms = []
    for k in range(1, len(query) + 1):
        prefix = query[:k]
        for p in presents:
            if p["query"] == prefix:
                first_ms.append(p["ms"])
                break
    if len(first_ms) < 2:
        return 0
    return max(first_ms[i] - first_ms[i - 1] for i in range(1, len(first_ms)))


def main():
    tmp = Path(tempfile.mkdtemp(prefix="dagda-filter-search-"))
    apps = []
    try:
        app_bin = tmp / "filter-search"
        client_bin = tmp / "dagda-client"
        for src, out in [("examples/filter-search", app_bin), ("examples/dagda-client", client_bin)]:
            subprocess.check_call(
                [str(ODIN), "build", src, "-collection:dagda=.", f"-out:{out}"],
                cwd=ROOT,
            )

        # ------------------------------------------------------------------
        # 1. Real 100,000-row rapid typing (default debounce = 30 ms, delay = 0)
        # ------------------------------------------------------------------
        app1 = FilterApp(app_bin, client_bin, tmp, "fast-100k", {"FILTER_DEBOUNCE_MS": "25"})
        apps.append(app1)
        assert "Matches: 100000 / 100000" in app1.inspect_role("filter.status")[0]["text"]
        app1.focus_input()

        query1 = "alpha ledger #40"
        latencies1 = app1.type_fast(query1)
        status1 = app1.wait_status_contains(f'Result: "{query1}"')
        expected1 = oracle_matches(query1)
        assert f"Matches: {len(expected1)} / 100000" in status1, (status1, len(expected1))

        # Check visible rows and their stable IDs (ROW_BASE + record index).
        rows1 = app1.inspect_role("filter.row")
        assert len(rows1) > 0, "expected visible rows"
        for idx, (rec, expected_text) in enumerate(expected1[:min(5, len(rows1))]):
            assert rows1[idx]["id"] == 1000 + rec, (rows1[idx], rec)
            assert rows1[idx]["text"] == expected_text, (rows1[idx], expected_text)

        deliveries1 = app1.read_deliveries()
        presents1 = app1.read_presents()
        assert_no_stale_results(deliveries1, presents1, query1)
        gap1 = max_typing_frame_gap_ms(presents1, query1)
        max_lat1 = max(latencies1)
        assert max_lat1 < 250.0, f"host blocked during rapid typing: max keystroke latency {max_lat1:.1f} ms"
        assert gap1 < 250, f"host blocked during rapid typing: max typing frame gap {gap1} ms"
        print(
            f"[1] 100k rapid typing ok: {len(expected1)} matches, "
            f"deliveries={len(deliveries1)}, max_key_ms={max_lat1:.1f}, max_frame_gap_ms={gap1}"
        )

        # No-match query + Clear button
        app1.type_fast("nomatchxyz")
        status_empty = app1.wait_status_contains("Matches: 0 / 100000")
        assert "Matches: 0 / 100000" in status_empty
        empty_els = app1.inspect_role("filter.empty")
        assert len(empty_els) == 1 and empty_els[0]["text"] == "No matching rows", empty_els

        app1.client("invoke", "2", "activate")
        status_cleared = app1.wait_status_contains("Matches: 100000 / 100000")
        assert 'Result: ""' in status_cleared, status_cleared
        first_row = app1.inspect_role("filter.row")[0]
        assert first_row["id"] == 1000 and first_row["text"] == "000000 alpha ledger #0", first_row
        print("[1b] empty state + Clear button restored all 100,000 rows cleanly")

        app1.quit()
        apps.remove(app1)

        # ------------------------------------------------------------------
        # 2. Out-of-order slow worker race (debounce=0, reverse delay, ignore cancel)
        #    "a" sleeps 125ms ... "alpha" sleeps 25ms. Even though "a" finishes
        #    100ms AFTER "alpha", Latest_Request MUST drop all stale answers.
        # ------------------------------------------------------------------
        app2 = FilterApp(
            app_bin, client_bin, tmp, "out-of-order",
            {
                "FILTER_DEBOUNCE_MS": "0",
                "FILTER_REVERSE_DELAY": "1",
                "FILTER_IGNORE_CANCEL": "1",
            },
        )
        apps.append(app2)
        app2.focus_input()

        query2 = "alpha"
        latencies2 = app2.type_fast(query2)
        status2 = app2.wait_status_contains(f'Result: "{query2}"')
        expected2 = oracle_matches(query2)
        assert f"Matches: {len(expected2)} / 100000" in status2, status2

        # Wait well past the slowest superseded worker ("a": 125ms) to prove
        # its late completion is dropped and NEVER overwrites "alpha".
        time.sleep(0.30)
        status2_after = app2.inspect_role("filter.status")[0]["text"]
        assert f'Result: "{query2}"' in status2_after and f"Matches: {len(expected2)} / 100000" in status2_after, (
            f"stale result overwrote final answer! after={status2_after!r}"
        )

        deliveries2 = app2.read_deliveries()
        presents2 = app2.read_presents()
        assert_no_stale_results(deliveries2, presents2, query2)
        gap2 = max_typing_frame_gap_ms(presents2, query2)
        max_lat2 = max(latencies2)
        # Workers are sleeping up to 125ms each, yet host keystrokes & frames must stay fast.
        assert max_lat2 < 100.0, f"host blocked waiting on slow worker: max keystroke latency {max_lat2:.1f} ms"
        assert gap2 < 100, f"host blocked waiting on slow worker: max typing frame gap {gap2} ms"
        print(
            f"[2] out-of-order slow worker race ok: deliveries={len(deliveries2)}, "
            f"max_key_ms={max_lat2:.1f}, max_frame_gap_ms={gap2}, no stale overwrite after 300ms"
        )
        app2.quit()
        apps.remove(app2)

        # ------------------------------------------------------------------
        # 3. Cooperative cancel under rapid typing (debounce=0, reverse delay)
        # ------------------------------------------------------------------
        app3 = FilterApp(
            app_bin, client_bin, tmp, "coop-cancel",
            {
                "FILTER_DEBOUNCE_MS": "0",
                "FILTER_REVERSE_DELAY": "1",
                "FILTER_IGNORE_CANCEL": "0",
            },
        )
        apps.append(app3)
        app3.focus_input()

        query3 = "zeta ticket"
        latencies3 = app3.type_fast(query3)
        status3 = app3.wait_status_contains(f'Result: "{query3}"')
        expected3 = oracle_matches(query3)
        assert f"Matches: {len(expected3)} / 100000" in status3, status3
        time.sleep(0.20)
        deliveries3 = app3.read_deliveries()
        presents3 = app3.read_presents()
        assert_no_stale_results(deliveries3, presents3, query3)
        max_lat3 = max(latencies3)
        assert max_lat3 < 100.0, f"host blocked during cooperative cancel burst: {max_lat3:.1f} ms"
        print(
            f"[3] cooperative cancel rapid typing ok: {len(expected3)} matches, "
            f"deliveries={len(deliveries3)}, max_key_ms={max_lat3:.1f}"
        )
        app3.quit()
        apps.remove(app3)

        # ------------------------------------------------------------------
        # 4. Debounce coalescing (debounce=120ms): rapid 5-char burst -> 1 delivery
        # ------------------------------------------------------------------
        app4 = FilterApp(
            app_bin, client_bin, tmp, "debounce",
            {"FILTER_DEBOUNCE_MS": "120"},
        )
        apps.append(app4)
        app4.focus_input()

        query4 = "omega"
        t0 = time.monotonic()
        app4.type_fast(query4)
        burst_ms = (time.monotonic() - t0) * 1000.0
        status4 = app4.wait_status_contains(f'Result: "{query4}"')
        expected4 = oracle_matches(query4)
        assert f"Matches: {len(expected4)} / 100000" in status4, status4
        deliveries4 = app4.read_deliveries()
        presents4 = app4.read_presents()
        assert_no_stale_results(deliveries4, presents4, query4)
        if burst_ms < 90.0:
            assert len(deliveries4) == 1, f"expected debounce to coalesce burst into 1 delivery, got {deliveries4}"
        print(
            f"[4] debounce coalescing ok: burst_ms={burst_ms:.1f}, "
            f"deliveries={len(deliveries4)}, matches={len(expected4)}"
        )
        app4.quit()
        apps.remove(app4)

        print("filter-search e2e: all checks passed")
        return 0
    finally:
        for app in apps:
            cleanup(app.proc)
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())

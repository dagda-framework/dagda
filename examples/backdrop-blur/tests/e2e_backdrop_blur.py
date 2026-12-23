#!/usr/bin/env python3
"""End-to-end acceptance test for in-window backdrop blur (#443).

Verifies:
  1. Deterministic --snap in both --dark and --light themes (byte-identical
     across repeated runs, distinct across themes, backdrop_blur metadata
     reported in --tree for surfaced elements).
  2. Live driver session under DAGDA_DAMAGE_CHECK=1 (with forced live blur on
     dummy/software) mutating background content behind the blurred popover and
     sidebar, confirming popover pixels update cleanly with zero damage check
     mismatches, and exercising the Chrome Popover, radius cycling, and theme
     toggle.
  3. Live OpenGL GPU renderer session under DAGDA_DAMAGE_CHECK=1 when
     offscreen/opengl is available, confirming genuine GPU blurring (distinct
     from software fallback) and clean dirty-region re-blurring on background
     mutation.
"""

from __future__ import annotations

import json
import os
import struct
import subprocess
import tempfile
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"


def run_odin_build(pkg: str, out: Path) -> None:
    cmd = [str(ODIN_SH), "build", pkg, "-collection:dagda=.", f"-out:{out}"]
    subprocess.run(cmd, cwd=ROOT, check=True)


def read_png_rgba(path: Path) -> tuple[int, int, bytes]:
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"{path}: not a PNG"
    pos = 8
    width = height = bit_depth = color_type = 0
    idat = bytearray()
    while pos < len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            width, height, bit_depth, color_type = struct.unpack(">IIBB", chunk[:10])
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    assert bit_depth == 8 and color_type in (2, 6), f"unsupported PNG: bd={bit_depth} ct={color_type}"
    bpp = 4 if color_type == 6 else 3
    raw = zlib.decompress(bytes(idat))
    stride = width * bpp
    out = bytearray(width * height * 4)
    prev = bytearray(stride)
    idx = 0
    for y in range(height):
        filt = raw[idx]
        idx += 1
        row = bytearray(raw[idx : idx + stride])
        idx += stride
        if filt == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif filt == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif filt == 3:
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif filt == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        prev = row
        dst_row = y * width * 4
        if bpp == 4:
            out[dst_row : dst_row + width * 4] = row
        else:
            for x in range(width):
                s = x * 3
                d = dst_row + x * 4
                out[d] = row[s]
                out[d + 1] = row[s + 1]
                out[d + 2] = row[s + 2]
                out[d + 3] = 255
    return width, height, bytes(out)


def region_diffs(a: tuple[int, int, bytes], b: tuple[int, int, bytes], x0: int, y0: int, x1: int, y1: int) -> int:
    wa, ha, ba = a
    wb, hb, bb = b
    assert (wa, ha) == (wb, hb), f"size mismatch: {(wa, ha)} vs {(wb, hb)}"
    diffs = 0
    for y in range(y0, y1):
        row = y * wa * 4
        for x in range(x0, x1):
            o = row + x * 4
            if ba[o : o + 3] != bb[o : o + 3]:
                diffs += 1
    return diffs


def wait_for_socket(sock: Path, proc: subprocess.Popen[bytes], timeout_s: float = 10.0) -> bool:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if sock.exists():
            return True
        if proc.poll() is not None:
            return False
        time.sleep(0.05)
    return sock.exists()


def main() -> int:
    build_dir = ROOT / "build"
    build_dir.mkdir(exist_ok=True)
    app_bin = build_dir / "backdrop-blur"
    client_bin = build_dir / "dagda-client"
    run_odin_build("examples/backdrop-blur", app_bin)
    run_odin_build("examples/dagda-client", client_bin)

    base_env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy")
    base_env.pop("DAGDA_BACKDROP_BLUR", None)

    with tempfile.TemporaryDirectory(prefix="dagda-backdrop-blur-") as tmp:
        tmp_path = Path(tmp)

        # 1. Deterministic --snap in dark and light modes.
        dark1 = tmp_path / "dark1.png"
        dark2 = tmp_path / "dark2.png"
        dark_tree = tmp_path / "dark.json"
        light1 = tmp_path / "light1.png"
        light2 = tmp_path / "light2.png"

        subprocess.run([str(app_bin), "--dark", "--snap", str(dark1), "--tree", str(dark_tree)], env=base_env, check=True, timeout=30)
        subprocess.run([str(app_bin), "--dark", "--snap", str(dark2)], env=base_env, check=True, timeout=30)
        subprocess.run([str(app_bin), "--light", "--snap", str(light1)], env=base_env, check=True, timeout=30)
        subprocess.run([str(app_bin), "--light", "--snap", str(light2)], env=base_env, check=True, timeout=30)

        assert dark1.read_bytes() == dark2.read_bytes(), "--snap --dark is not deterministic"
        assert light1.read_bytes() == light2.read_bytes(), "--snap --light is not deterministic"
        assert dark1.read_bytes() != light1.read_bytes(), "--dark and --light snaps should differ"

        tree_data = json.loads(dark_tree.read_text())
        for role, want_radius in (("blur.sidebar", 18), ("blur.popover", 18), ("blur.dock", 18)):
            nodes = [e for e in tree_data["elements"] if e["role"] == role]
            assert len(nodes) == 1, f"expected {role} in tree: {nodes}"
            assert "surface" in nodes[0] and "backdrop_blur" in nodes[0]["surface"], (
                f"expected surface.backdrop_blur on {role} in driver tree, got {nodes[0]}"
            )
            assert nodes[0]["surface"]["backdrop_blur"]["radius"] == want_radius, (
                f"unexpected blur radius on {role}: {nodes[0]['surface']['backdrop_blur']}"
            )

        snap_dark_img = read_png_rgba(dark1)
        assert snap_dark_img[:2] == (920, 580), f"unexpected snap size {snap_dark_img[:2]}"

        # 2. Live driver session under DAGDA_DAMAGE_CHECK=1 with live blur forced on software.
        sock_sw = tmp_path / "sw.sock"
        sw_live_env = dict(base_env, DAGDA_DAMAGE_CHECK="1", DAGDA_BACKDROP_BLUR="1")
        proc = subprocess.Popen(
            [str(app_bin), "--dark", "--socket", str(sock_sw)],
            env=sw_live_env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        try:
            assert wait_for_socket(sock_sw, proc), "software live socket did not appear"
            st1 = json.loads(subprocess.check_output([str(client_bin), str(sock_sw), "inspect", "blur.status"], text=True))
            assert "Coral & Teal" in st1["elements"][0]["text"], st1

            pop_before = tmp_path / "pop_before.png"
            subprocess.run([str(client_bin), str(sock_sw), "capture", "50", "--out", str(pop_before)], check=True)

            # Mutate background behind blurred popover + sidebar.
            subprocess.run([str(client_bin), str(sock_sw), "invoke", "34", "activate"], check=True)
            st2 = json.loads(subprocess.check_output([str(client_bin), str(sock_sw), "inspect", "blur.status"], text=True))
            assert "Emerald & Violet" in st2["elements"][0]["text"], st2

            pop_after = tmp_path / "pop_after.png"
            subprocess.run([str(client_bin), str(sock_sw), "capture", "50", "--out", str(pop_after)], check=True)

            img_b = read_png_rgba(pop_before)
            img_a = read_png_rgba(pop_after)
            # Sample strictly in the blurred area below the description text and above the meta line.
            d_pop = region_diffs(img_b, img_a, 24, 130, 330, 165)
            assert d_pop > 1000, f"expected blurred popover pixels to update after background shift, got {d_pop} diffs"

            # Open built-in Chrome Popover (Palette.chrome_popup_surface.backdrop_blur), shift bg, close.
            subprocess.run([str(client_bin), str(sock_sw), "invoke", "38", "activate"], check=True)
            subprocess.run([str(client_bin), str(sock_sw), "invoke", "34", "activate"], check=True)
            subprocess.run([str(client_bin), str(sock_sw), "capture", "--out", str(tmp_path / "chrome_pop.png")], check=True)
            subprocess.run([str(client_bin), str(sock_sw), "invoke", "38", "activate"], check=True)

            # Cycle radius to 0 (fallback) and back, then toggle theme.
            for _ in range(4):
                subprocess.run([str(client_bin), str(sock_sw), "invoke", "36", "activate"], check=True)
            subprocess.run([str(client_bin), str(sock_sw), "invoke", "37", "activate"], check=True)
            subprocess.run([str(client_bin), str(sock_sw), "capture", "--out", str(tmp_path / "after_theme.png")], check=True)
        finally:
            proc.terminate()
            try:
                _, stderr_bytes = proc.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                _, stderr_bytes = proc.communicate()
            stderr_txt = stderr_bytes.decode("utf-8", errors="replace")
            assert "DAGDA_DAMAGE_CHECK FAILED" not in stderr_txt, f"damage check failed:\n{stderr_txt}"

        # 3. Live OpenGL GPU session under DAGDA_DAMAGE_CHECK=1 (when offscreen/opengl is available).
        #    Fail loudly if the app hangs, crashes, or exits for any reason other than
        #    SDL reporting offscreen/OpenGL unavailable on this host.
        gl_note = "no offscreen/opengl on this host"
        require_gl = os.environ.get("DAGDA_REQUIRE_GL", "") in ("1", "true", "yes")
        sock_gl = tmp_path / "gl.sock"
        gl_env = dict(
            os.environ,
            SDL_VIDEODRIVER="offscreen",
            SDL_RENDER_DRIVER="opengl",
            SDL_AUDIODRIVER="dummy",
            DAGDA_DAMAGE_CHECK="1",
        )
        gl_env.pop("DAGDA_BACKDROP_BLUR", None)
        gl_proc = subprocess.Popen(
            [str(app_bin), "--dark", "--socket", str(sock_gl)],
            env=gl_env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        gl_started = False
        gl_err_txt = ""
        try:
            if wait_for_socket(sock_gl, gl_proc, timeout_s=8.0):
                gl_started = True
                gl_before = tmp_path / "gl_before.png"
                gl_after = tmp_path / "gl_after.png"
                subprocess.run([str(client_bin), str(sock_gl), "capture", "--out", str(gl_before)], check=True)
                subprocess.run([str(client_bin), str(sock_gl), "invoke", "34", "activate"], check=True)
                subprocess.run([str(client_bin), str(sock_gl), "capture", "--out", str(gl_after)], check=True)

                gl_img1 = read_png_rgba(gl_before)
                gl_img2 = read_png_rgba(gl_after)
                # Live GPU blur inside the popover must differ visibly from the deterministic software fallback.
                vs_fallback = region_diffs(gl_img1, snap_dark_img, 456, 250, 770, 290)
                assert vs_fallback > 1000, f"expected live OpenGL blur to differ from software fallback, got {vs_fallback} diffs"
                # Mutating the background behind the popover must update the blurred popover pixels.
                gl_mut = region_diffs(gl_img1, gl_img2, 456, 250, 770, 290)
                assert gl_mut > 1000, f"expected live OpenGL popover to re-blur on background mutation, got {gl_mut} diffs"
                gl_note = f"opengl live OK (vs_fallback={vs_fallback}, bg_shift={gl_mut})"
            else:
                rc = gl_proc.poll()
                if rc is None:
                    gl_proc.kill()
                    _, gl_err = gl_proc.communicate(timeout=5)
                    gl_err_txt = gl_err.decode("utf-8", errors="replace")
                    raise AssertionError(f"OpenGL app hung without opening socket:\n{gl_err_txt}")
                _, gl_err = gl_proc.communicate(timeout=5)
                gl_err_txt = gl_err.decode("utf-8", errors="replace")
                gl_unavailable = (
                    rc == 1
                    and (
                        "SDL_Init failed:" in gl_err_txt
                        or "SDL_CreateWindowAndRenderer failed:" in gl_err_txt
                    )
                )
                if require_gl or not gl_unavailable:
                    raise AssertionError(
                        f"OpenGL app failed unexpectedly (rc={rc}, require_gl={require_gl}):\n{gl_err_txt}"
                    )
        finally:
            if gl_started:
                gl_proc.terminate()
                try:
                    _, gl_err = gl_proc.communicate(timeout=5)
                except subprocess.TimeoutExpired:
                    gl_proc.kill()
                    _, gl_err = gl_proc.communicate()
                gl_err_txt = gl_err.decode("utf-8", errors="replace")
            assert "DAGDA_DAMAGE_CHECK FAILED" not in gl_err_txt, f"OpenGL damage check failed:\n{gl_err_txt}"

        print(f"e2e_backdrop_blur: OK (--snap dark/light deterministic, sw-live damage check clean, {gl_note})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

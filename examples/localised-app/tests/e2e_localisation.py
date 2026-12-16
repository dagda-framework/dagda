#!/usr/bin/env python3
"""Switch one live window, render each startup locale, and check catalogue coverage."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

APP = Path(__file__).resolve().parents[1]
ROOT = APP.parents[1]
# title, singular, dual/count 2, count 3, number, date
EXPECTED = {
    "en": ("Reading list", "1 book", "2 books", "3 books", "12,345.67", "12/16/26"),
    "de": ("Leseliste", "1 Buch", "2 Bücher", "3 Bücher", "12.345,67", "16.12.26"),
    "ar": ("قائمة القراءة", "كتاب واحد", "كتابان", "3 كتب", "12,345.67", "16\u200f/12\u200f/2026"),
    "ja": ("読書リスト", "1 冊", "2 冊", "3 冊", "12,345.67", "2026/12/16"),
}


def run(*cmd, **kw):
    return subprocess.run(cmd, check=True, timeout=60, **kw)


def check_view(elements, lang, count):
    rows = {e["role"]: e for e in elements}
    expected = EXPECTED[lang]
    for role, index in (("title", 0), ("count", count), ("number", 4), ("date", 5)):
        assert rows["reading." + role]["text"] == expected[index], (lang, role, rows)
    left = rows["language.en"]["bounds"]["x"]
    right = rows["language.ja"]["bounds"]["x"]
    assert (left > right) == (lang == "ar"), (lang, left, right)


def check_keys(tmp):
    cli = [sys.executable, ROOT / "scripts/dagda-package.py", "i18n"]
    ids = run(*cli, "extract", APP, capture_output=True, text=True).stdout.splitlines()
    assert ids == ["reading.add", "reading.count", "reading.title"], ids
    run(*cli, "check", APP)
    (tmp / "fixture.odin").write_text(
        '/* /* nested */ i18n.key("comment") */\n\x60i18n.key("string")\x60\ni18n.key("needed")',
        encoding="utf8")
    (tmp / "en.json").write_text('{"old":"Old"}')
    (tmp / "de.json").write_text('{"needed":"Gut"}')
    result = subprocess.run([*cli, "check", tmp, "--locales", tmp], capture_output=True, text=True)
    assert result.returncode == 1 and "en.json: missing needed" in result.stdout, result
    assert "de.json: needed missing from en.json" in result.stdout
    (tmp / "en.json").write_text('{"needed":"Needed"}')
    (tmp / "de.json").write_text('{}')
    check = [*cli, "check", tmp, "--locales", tmp]
    assert "warning: missing needed" in run(*check, capture_output=True, text=True).stdout
    result = subprocess.run([*check, "--strict"], capture_output=True, text=True)
    assert result.returncode == 1 and "de.json: missing needed" in result.stdout, result


def main():
    out = ROOT / "build/localisation"
    out.mkdir(parents=True, exist_ok=True)
    for source, name in ((APP, "app"), (ROOT / "examples/dagda-client", "client")):
        run(ROOT / "scripts/odin.sh", "build", source, "-collection:dagda=.", f"-out:{out / name}", cwd=ROOT)
    with tempfile.TemporaryDirectory(prefix="dagda-loc-", dir="/tmp") as tmpdir:
        tmp = Path(tmpdir)
        check_keys(tmp)
        for lang in EXPECTED:
            png, tree = out / f"{lang}.png", out / f"{lang}.json"
            run(out / "app", "--snap", png, "--tree", tree, env=dict(os.environ, DAGDA_LOCALE=lang))
            assert png.read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
            check_view(json.loads(tree.read_bytes())["elements"], lang, 1)
        if sys.platform.startswith("linux"):
            env = dict(os.environ, LANG="ja_JP.UTF-8", LC_MESSAGES="ar", LC_ALL="de_AT.UTF-8")
            env.pop("DAGDA_LOCALE", None)
            env.pop("SDL_PREFERRED_LOCALES", None)
            env["LANGUAGE"] = "fr:ja"
            for variable, lang in (("LC_ALL", "de"), ("LC_MESSAGES", "ar"), ("LANG", "ja")):
                tree = tmp / "system.json"
                run(out / "app", "--tree", tree, env=env)
                check_view(json.loads(tree.read_bytes())["elements"], lang, 1)
                env.pop(variable)
            env["LANG"] = "C"
            run(out / "app", "--tree", tree, env=env)
            check_view(json.loads(tree.read_bytes())["elements"], "ja", 1)
        sock = tmp / "app.sock"
        env = dict(os.environ, SDL_PREFERRED_LOCALES="fr,de_AT")
        for name in ("DAGDA_LOCALE", "LC_ALL", "LC_MESSAGES"):
            env.pop(name, None)
        proc = subprocess.Popen([out / "app", "--socket", sock], env=env)

        def client(*args):
            response = json.loads(run(out / "client", sock, *args, capture_output=True).stdout)
            assert response["ok"], response
            return response

        try:
            deadline = time.monotonic() + 10
            while not sock.is_socket():
                assert proc.poll() is None and time.monotonic() < deadline, "socket startup failed"
                time.sleep(.02)
            def appearance():
                return client("appearance")["locale"]

            assert appearance() == "de-AT"
            check_view(client("inspect")["elements"], "de", 1)
            for count in (1, 2, 3):
                if count > 1:
                    client("invoke", "8", "activate")
                for lang in EXPECTED:
                    assert client("prefer", "--locale", lang)["locale"] == lang
                    assert appearance() == lang
                    check_view(client("inspect")["elements"], lang, count)
            rejected = subprocess.run([out / "client", sock, "prefer", "--locale", "fr"],
                                      capture_output=True, timeout=10)
            assert json.loads(rejected.stdout) == {"ok": False, "error": "Unsupported_Locale"}
            assert appearance() == "ja"
            check_view(client("inspect")["elements"], "ja", 3)
            client("invoke", "11", "activate")
            assert appearance() == "de"
            check_view(client("inspect")["elements"], "de", 3)
            client("prefer", "--reset")
            assert appearance() == "de-AT"
            check_view(client("inspect")["elements"], "de", 3)
        finally:
            proc.terminate()
            proc.wait(timeout=10)
        assert proc.returncode == 0
    print("PASS: four locale snapshots, live switches, plural counts and catalogue coverage")


if __name__ == "__main__":
    main()

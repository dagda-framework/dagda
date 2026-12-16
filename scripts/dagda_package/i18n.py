"""Extract literal i18n.key calls from Odin sources and compare JSON catalogues."""
import json
import re
from pathlib import Path

from .util import PackagingError

# Keep strings and runes atomic so examples inside them cannot become calls.
TOKEN = re.compile(r"""//[^\n]*|/\*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`[^`]*`|\w+|\s+|.""", re.S)
COMMENT = re.compile(r"/\*|\*/")
KEY = re.compile(r"[A-Za-z0-9_.-]+")


def tokens(text):
    pos = 0
    while pos < len(text):
        token = TOKEN.match(text, pos)
        word = token.group()
        pos = token.end()
        if word == "/*":
            depth = 1
            while depth:
                delimiter = COMMENT.search(text, pos)
                if delimiter is None:
                    raise PackagingError("unterminated Odin block comment")
                depth += 1 if delimiter.group() == "/*" else -1
                pos = delimiter.end()
        elif not word.isspace() and not word.startswith("//"):
            yield word


def extract(app):
    keys = set()
    sources = sorted(app.rglob("*.odin"))
    if not sources:
        raise PackagingError(f"{app}: no Odin sources")
    for path in sources:
        words = list(tokens(path.read_text(encoding="utf8")))
        for i, word in enumerate(words):
            if word != "i18n" or words[i+1:i+4] != [".", "key", "("]:
                continue
            arg = words[i+4:i+6]
            if (len(arg) != 2 or arg[1] != ")" or arg[0][0] not in ('"', '`')
                    or not KEY.fullmatch(arg[0][1:-1])):
                raise PackagingError(f"{path}: i18n.key requires a literal catalogue ID")
            keys.add(arg[0][1:-1])
    return keys


def catalogue(pairs):
    result = {}
    for key, value in pairs:
        if key in result or not isinstance(value, str):
            raise ValueError(f"duplicate key or non-string message: {key}")
        result[key] = value
    return result


def run(args):
    try:
        keys = extract(args.app)
        if args.mode == "extract":
            for key in sorted(keys):
                print(key)
            return 0
        directory = args.locales or args.app / "locales"
        paths = sorted(directory.glob("*.json"))
        if directory / (args.source + ".json") not in paths:
            raise PackagingError(f"missing source catalogue {args.source}.json in {directory}")
        by_path = {}
        for path in paths:
            try:
                data = json.loads(path.read_text(encoding="utf8"), object_pairs_hook=catalogue)
                if not isinstance(data, dict):
                    raise ValueError("expected an object of messages")
            except ValueError as error:
                raise PackagingError(f"{path}: {error}") from error
            by_path[path] = data.keys()
        source_path = directory / (args.source + ".json")
        source = by_path[source_path]
        clean = True
        for path, ids in by_path.items():
            required = keys if path == source_path else source
            for key in sorted(required - ids):
                error = path == source_path or args.strict
                print(f"{path.name}: {'missing' if error else 'warning: missing'} {key}")
                clean &= not error
            for key in sorted(ids - required):
                if path != source_path:
                    print(f"{path.name}: {key} missing from {source_path.name}")
                    clean = False
                else:
                    print(f"{path.name}: warning: unused {key}")
        return 0 if clean else 1
    except OSError as error:
        raise PackagingError(str(error)) from error

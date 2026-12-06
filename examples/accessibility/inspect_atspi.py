#!/usr/bin/env python3
"""Inspect a running Dagda application's AT-SPI2 accessibility tree as JSON.

This is a scripted AT-SPI2 tree inspection tool for CI and debugging. It is NOT
a screen reader; real screen-reader verification runs Orca separately.
"""

import argparse
import json
import sys
import time

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import Atspi


def dump_node(node):
    role_name = node.get_role_name() or ""
    name = node.get_name() or ""
    try:
        accessible_id = node.get_accessible_id() or ""
    except Exception:
        accessible_id = ""

    states = []
    try:
        state_set = node.get_state_set()
        if state_set is not None:
            states = sorted(s.value_nick for s in state_set.get_states())
    except Exception:
        pass

    attrs = {}
    try:
        attrs = dict(node.get_attributes() or {})
    except Exception:
        pass

    interfaces = []
    try:
        interfaces = sorted(node.get_interfaces() or [])
    except Exception:
        pass

    info = {
        "role": role_name,
        "name": name,
        "accessible_id": accessible_id,
        "states": states,
        "attributes": attrs,
        "interfaces": interfaces,
    }

    if "Text" in interfaces:
        try:
            char_count = Atspi.Text.get_character_count(node)
            text = Atspi.Text.get_text(node, 0, char_count)
            caret = Atspi.Text.get_caret_offset(node)
            n_sel = Atspi.Text.get_n_selections(node)
            sels = []
            for i in range(n_sel):
                r = Atspi.Text.get_selection(node, i)
                sels.append([r.start_offset, r.end_offset])
            info["text"] = {
                "value": text,
                "character_count": char_count,
                "caret": caret,
                "selections": sels,
            }
        except Exception as e:
            info["text_error"] = str(e)

    if "Action" in interfaces:
        try:
            n_act = Atspi.Action.get_n_actions(node)
            acts = []
            for i in range(n_act):
                acts.append(Atspi.Action.get_localized_name(node, i))
            info["actions"] = acts
        except Exception as e:
            info["actions_error"] = str(e)

    children = []
    try:
        count = node.get_child_count()
        for i in range(count):
            child = node.get_child_at_index(i)
            if child is not None:
                children.append(dump_node(child))
    except Exception:
        pass
    info["children"] = children
    return info


def find_app(app_name: str, timeout: float):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        desktop = Atspi.get_desktop(0)
        count = desktop.get_child_count()
        for i in range(count):
            app = desktop.get_child_at_index(i)
            if app is not None and (app.get_name() or "") == app_name:
                return app
        time.sleep(0.05)
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app-name", default="Dagda Accessibility")
    parser.add_argument("--timeout", type=float, default=5.0)
    args = parser.parse_args()

    app = find_app(args.app_name, args.timeout)
    if app is None:
        print(f"AT-SPI2 application {args.app_name!r} not found within {args.timeout}s", file=sys.stderr)
        return 1

    print(json.dumps(dump_node(app), ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

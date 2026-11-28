"""Publish or check the offline OpenAPI document from the host's own contract."""

import argparse
import json
from pathlib import Path

from room_server.contract import specification


def export(check=False):
    path = Path(__file__).resolve().parent / "handoff" / "openapi.json"
    contents = json.dumps(specification(), ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    if check:
        if not path.exists() or path.read_text(encoding="utf8") != contents:
            raise SystemExit("Offline contract differs from the host")
    else:
        path.write_text(contents, encoding="utf8")
    return path


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--check", action="store_true")
    action.add_argument("--write", action="store_true", help="write the offline contract (the default)")
    print(export(parser.parse_args().check))

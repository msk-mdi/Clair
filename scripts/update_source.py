#!/usr/bin/env python3
"""Add or replace a release in source.json, the SideStore / AltStore source.

Usage:
  scripts/update_source.py --version 1.2.1 --build 6 --date 2026-12-17T13:59:54Z \
      --size 6065353 --url https://github.com/msk-mdi/Clair/releases/download/v1.2.1/Clair.ipa \
      [--notes-file notes.txt]

The newest version (by date) is mirrored into the app's legacy top-level fields,
which older AltStore / SideStore builds still read.
"""

import argparse
import json
import pathlib

SOURCE = pathlib.Path(__file__).resolve().parent.parent / "source.json"
BUNDLE_ID = "com.clair.Clair"


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--date", required=True, help="ISO 8601, e.g. 2026-12-17T13:59:54Z")
    parser.add_argument("--size", required=True, type=int)
    parser.add_argument("--url", required=True)
    parser.add_argument("--notes-file")
    parser.add_argument("--min-os", default="17.0")
    args = parser.parse_args()

    notes = ""
    if args.notes_file:
        notes = pathlib.Path(args.notes_file).read_text(encoding="utf-8").strip()

    source = json.loads(SOURCE.read_text(encoding="utf-8"))
    app = next(a for a in source["apps"] if a["bundleIdentifier"] == BUNDLE_ID)

    entry = {
        "version": args.version,
        "buildVersion": args.build,
        "date": args.date,
        "localizedDescription": notes or f"Clair {args.version}",
        "downloadURL": args.url,
        "size": args.size,
        "minOSVersion": args.min_os,
    }

    versions = [v for v in app.get("versions", []) if v["version"] != args.version]
    versions.append(entry)
    versions.sort(key=lambda v: v["date"], reverse=True)
    app["versions"] = versions

    latest = versions[0]
    app["version"] = latest["version"]
    app["versionDate"] = latest["date"]
    app["versionDescription"] = latest["localizedDescription"]
    app["downloadURL"] = latest["downloadURL"]
    app["size"] = latest["size"]

    SOURCE.write_text(json.dumps(source, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"source.json: {args.version} ({args.build}), latest is {latest['version']}")


if __name__ == "__main__":
    main()

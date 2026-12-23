#!/usr/bin/env python3
"""Validate or update Resources/UpdateLog.json, keeping the newest 100 entries."""

import argparse
from datetime import date
import json
import os
from pathlib import Path
import plistlib
import re
import tempfile

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_PATH = ROOT / "Resources" / "UpdateLog.json"
MAX_ENTRIES = 100
MAX_BYTES = 256 * 1024
MAX_CHANGES = 32
MAX_CHANGE_CHARACTERS = 1000
MAX_TITLE_CHARACTERS = 120
VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
BUILD = re.compile(r"[1-9][0-9]*")
DATE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")
ENTRY_KEYS = {"version", "build", "date", "title", "changes"}


def version_number(value):
    if not isinstance(value, str) or not VERSION.fullmatch(value):
        raise ValueError(f"Invalid version {value!r}; expected MAJOR.MINOR.PATCH")
    return tuple(map(int, value.split(".")))


def validate(payload):
    if not isinstance(payload, dict) or set(payload) != {"schemaVersion", "entries"}:
        raise ValueError("Root must contain exactly schemaVersion and entries")
    if payload["schemaVersion"] != 1:
        raise ValueError("schemaVersion must be 1")
    entries = payload["entries"]
    if not isinstance(entries, list) or not 1 <= len(entries) <= MAX_ENTRIES:
        raise ValueError(f"entries must contain 1..{MAX_ENTRIES} records")
    versions = set()
    builds = set()
    previous_version = previous_build = previous_date = None
    for index, entry in enumerate(entries):
        where = f"entries[{index}]"
        if not isinstance(entry, dict) or set(entry) != ENTRY_KEYS:
            raise ValueError(f"{where}: expected exactly {sorted(ENTRY_KEYS)}")
        version = entry["version"]
        number = version_number(version)
        if version in versions:
            raise ValueError(f"{where}: duplicate version {version}")
        if previous_version is not None and number >= previous_version:
            raise ValueError(f"{where}: entries must be newest first by version")
        versions.add(version)
        previous_version = number

        build = entry["build"]
        if not isinstance(build, str) or not BUILD.fullmatch(build):
            raise ValueError(f"{where}: build must be a positive integer string without leading zeroes")
        build_number = int(build)
        if build in builds:
            raise ValueError(f"{where}: duplicate build {build}")
        if previous_build is not None and build_number >= previous_build:
            raise ValueError(f"{where}: entries must be newest first by build")
        builds.add(build)
        previous_build = build_number

        day = entry["date"]
        if not isinstance(day, str) or not DATE.fullmatch(day):
            raise ValueError(f"{where}: date must be YYYY-MM-DD")
        try:
            date.fromisoformat(day)
        except ValueError as error:
            raise ValueError(f"{where}: invalid calendar date {day}") from error
        if previous_date is not None and day > previous_date:
            raise ValueError(f"{where}: entries must be newest first by date")
        previous_date = day

        title = entry["title"]
        if (not isinstance(title, str) or not title or title.strip() != title
                or len(title) > MAX_TITLE_CHARACTERS or any(ord(ch) < 32 for ch in title)):
            raise ValueError(f"{where}: title must be non-empty single-line text up to {MAX_TITLE_CHARACTERS} characters")
        changes = entry["changes"]
        if not isinstance(changes, list) or not 1 <= len(changes) <= MAX_CHANGES:
            raise ValueError(f"{where}: changes must contain 1..{MAX_CHANGES} strings")
        for change_index, change in enumerate(changes):
            if (not isinstance(change, str) or not change or change.strip() != change
                    or len(change) > MAX_CHANGE_CHARACTERS):
                raise ValueError(
                    f"{where}.changes[{change_index}]: expected non-empty trimmed text up to {MAX_CHANGE_CHARACTERS} characters"
                )
    return entries


def validate_host(path, entries):
    info_path = path.parent / "Info.plist"
    if not info_path.is_file():
        return
    with info_path.open("rb") as source:
        info = plistlib.load(source)
    version = info.get("CFBundleShortVersionString")
    build = info.get("CFBundleVersion")
    if not isinstance(version, str) or not isinstance(build, str):
        raise ValueError("Info.plist must define CFBundleShortVersionString and CFBundleVersion")
    newest = entries[0]
    if newest["version"] != version or newest["build"] != build:
        raise ValueError(
            f"newest update log v{newest['version']} (build {newest['build']}) "
            f"does not match host {version} (build {build})"
        )


def load(path, check_host=True):
    if path.stat().st_size > MAX_BYTES:
        raise ValueError(f"file exceeds {MAX_BYTES} bytes")
    with path.open(encoding="utf-8") as source:
        payload = json.load(source)
    entries = validate(payload)
    if check_host:
        validate_host(path, entries)
    return payload, entries


def write_atomic(path, payload):
    text = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
    if len(text.encode("utf-8")) > MAX_BYTES:
        raise ValueError(f"file would exceed {MAX_BYTES} bytes")
    descriptor, temporary = tempfile.mkstemp(dir=path.parent, prefix=".UpdateLog.", suffix=".tmp")
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as output:
            output.write(text)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    except Exception:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--path", type=Path, default=DEFAULT_PATH)
    parser.add_argument("--check", action="store_true", help="Validate the JSON file (default)")
    parser.add_argument("--add", action="store_true", help="Prepend an entry and retain the newest 100 entries")
    parser.add_argument("--version")
    parser.add_argument("--build")
    parser.add_argument("--date")
    parser.add_argument("--title")
    parser.add_argument("--change", action="append", default=[], help="Changelog bullet; repeat for multiple changes")
    args = parser.parse_args()
    if args.check and args.add:
        parser.error("Choose either --check or --add")
    try:
        payload, entries = load(args.path, check_host=not args.add)
        if args.add:
            missing = [name for name in ("version", "build", "date", "title") if not getattr(args, name)]
            if missing or not args.change:
                parser.error("--add requires --version, --build, --date, --title and at least one --change")
            newest_version = version_number(entries[0]["version"])
            new_version = version_number(args.version)
            if new_version <= newest_version:
                raise ValueError(f"--version {args.version} must be newer than {entries[0]['version']}")
            if int(args.build) <= int(entries[0]["build"]):
                raise ValueError(f"--build {args.build} must be newer than {entries[0]['build']}")
            entry = {
                "version": args.version,
                "build": args.build,
                "date": args.date,
                "title": args.title,
                "changes": args.change,
            }
            payload = {"schemaVersion": 1, "entries": [entry, *entries]}
            trimmed = payload["entries"][MAX_ENTRIES:]
            payload["entries"] = payload["entries"][:MAX_ENTRIES]
            validate(payload)
            validate_host(args.path, payload["entries"])
            write_atomic(args.path, payload)
            entries = payload["entries"]
            if trimmed:
                print("Dropped oldest update log: " + ", ".join(item["version"] for item in trimmed))
        else:
            validate(payload)
        print(f"UpdateLog OK: {len(entries)} entries (v{entries[0]['version']} ... v{entries[-1]['version']})")
    except (OSError, ValueError, json.JSONDecodeError) as error:
        parser.exit(1, f"UpdateLog failed: {error}\n")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Bundle display metadata without installing plugins or changing the online catalog."""
import argparse
import json
from pathlib import Path

root = Path(__file__).resolve().parent.parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--check", action="store_true", help="Check committed resource freshness without writing")
args = parser.parse_args()
display_names = json.loads((root / "Plugins/display-names.json").read_text())
if not isinstance(display_names, dict) or any(
    not isinstance(name, str) or not (1 <= len(name) <= 80) or name != name.strip()
    for name in display_names.values()
):
    raise SystemExit("Invalid bundled plugin display names")
presentations = []
for source in sorted((root / "Plugins").glob("*/manifest.json")):
    manifest = json.loads(source.read_text())
    item = {key: manifest[key] for key in ("id", "repository", "version", "name", "summary")}
    if manifest["id"] in display_names:
        item["displayName"] = display_names[manifest["id"]]
    if "icon" in manifest:
        item["icon"] = {key: manifest["icon"][key] for key in ("symbol", "tint")}
    item["readmeURL"] = manifest["repository"].rstrip("/") + "/blob/main/" + source.parent.relative_to(root).as_posix() + "/README.md"
    # README is loaded from the exact installed/downloaded package, never replaced by a newer bundled version.
    presentations.append(item)
if unknown := display_names.keys() - {item["id"] for item in presentations}:
    raise SystemExit("Unknown plugin IDs in display-names.json: " + ", ".join(sorted(unknown)))
destination = root / "Sources/Untitled/Resources/BundledPlugins.json"
text = json.dumps(presentations, ensure_ascii=False, indent=2) + "\n"
if len(text.encode("utf-8")) > 1024 * 1024:
    raise SystemExit("Bundled plugin display metadata exceeds 1 MiB")
if args.check:
    if not destination.is_file() or destination.read_text() != text:
        raise SystemExit("Plugin display metadata is stale: run python3 scripts/prepare-plugin-resources.py")
else:
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(text)

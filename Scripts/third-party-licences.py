#!/usr/bin/env python3
"""Makes and checks THIRD_PARTY_LICENSES.txt, the licences of what this product contains.

    python3 Scripts/third-party-licences.py update [--sources DIR]...
    python3 Scripts/third-party-licences.py check [--all] [--sources DIR]...

What goes in the file is in licences/components.json, beside this script. The texts come from the
packages fetched by SwiftPM (run "swift package resolve" first; --sources names another folder that
holds them) and, for what does not come from a package, from the .txt files beside components.json.

check fails when a dependency of a Package.resolved, or a folder of vendored code, is neither in the
file nor listed as not shipped. It also compares the texts, for the packages it finds; with --all,
a package it does not find is a failure.

The same script is in WiredSwift, Wired-macOS, WiredBot and wire: change the four together.
"""
import argparse
import json
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
ROOT = SCRIPT_DIR.parent
CONFIG_DIR = SCRIPT_DIR / "licences"
OUTPUT = ROOT / "THIRD_PARTY_LICENSES.txt"
RULE = "=" * 80


def identity(pin):
    """aexml, for https://github.com/tadija/AEXML.git (what SwiftPM calls the package)."""
    location = pin.get("location") or pin.get("repositoryURL")
    name = location.rstrip("/").rsplit("/", 1)[-1].lower()
    return name[:-4] if name.endswith(".git") else name


def resolved_packages(config):
    packages = {}
    for name in config["resolved"]:
        data = json.loads((ROOT / name).read_text())
        for pin in data.get("pins") or data["object"]["pins"]:
            packages.setdefault(identity(pin), name)
    return packages


def heading(component):
    return "\n".join([RULE, component["name"], component["address"], "Used: " + component["used"], RULE])


def find(name, sources):
    return next((folder / name for folder in sources if (folder / name).is_file()), None)


def section(component, sources):
    """The part of the file about one component, or None when one of its texts is not found."""
    paths = [find(name, sources) for name in component["texts"]]
    if None in paths:
        return None
    texts = [path.read_text(encoding="utf-8").replace("\r\n", "\n").strip("\n") for path in paths]
    return heading(component) + "\n\n" + "\n\n".join(texts) + "\n"


def introduction(config):
    names = "\n".join(f"  - {component['name']}" for component in config["components"])
    return "\n".join(config["introduction"]) + "\n\n" + names + "\n"


def check(config, sources, everything):
    errors = []
    known = {component.get("package") for component in config["components"]} - {None}
    not_shipped = config["not_shipped"]
    packages = resolved_packages(config)
    for package, origin in sorted(packages.items()):
        if package not in known and package not in not_shipped:
            errors.append(f"{package} ({origin}) has no entry in {CONFIG_DIR.name}/components.json")
    for package in sorted((known | set(not_shipped)) - set(packages)):
        errors.append(f"{package} is in components.json and no longer in a Package.resolved")

    texts = [text for component in config["components"] for text in component["texts"]]
    for name in config["vendored"]:
        for folder in filter(Path.is_dir, (source / name for source in sources)):
            for child in filter(Path.is_dir, sorted(folder.iterdir())):
                if f"{name}/{child.name}" in config.get("vendored_not_shipped", {}):
                    continue
                if not any(text.startswith(f"{name}/{child.name}/") for text in texts):
                    errors.append(f"{name}/{child.name} has no entry in components.json")

    content = OUTPUT.read_text(encoding="utf-8") if OUTPUT.is_file() else ""
    expected = [introduction(config)]
    for component in config["components"]:
        part = section(component, sources)
        if part is None and everything:
            errors.append(f"{component['name']}: licence text not found, run swift package resolve")
        elif part is None:
            print(f"note: {component['name']} is not fetched, its text is not compared")
        expected.append(part or heading(component))
    if any(part not in content for part in expected) or content.count("\n" + RULE + "\n") != 2 * len(config["components"]):
        errors.append(f"{OUTPUT.name} is not up to date, run: python3 {Path(__file__).name} update")
    return errors


def update(config, sources):
    parts = [introduction(config)]
    for component in config["components"]:
        part = section(component, sources)
        if part is None:
            return [f"{component['name']}: licence text not found, run swift package resolve"]
        parts.append(part)
    OUTPUT.write_text("\n".join(parts), encoding="utf-8")
    return []


def main():
    parser = argparse.ArgumentParser(description="Makes and checks THIRD_PARTY_LICENSES.txt.")
    parser.add_argument("command", choices=["update", "check"])
    parser.add_argument("--all", action="store_true", help="check: every licence text must be found")
    parser.add_argument("--sources", action="append", default=[], type=Path, help="folder that holds the packages")
    arguments = parser.parse_args()

    config = json.loads((CONFIG_DIR / "components.json").read_text(encoding="utf-8"))
    sources = arguments.sources + [ROOT / name for name in config["sources"]] + [ROOT, CONFIG_DIR]
    if arguments.command == "update":
        errors = update(config, sources)
    else:
        errors = check(config, sources, arguments.all)
    for error in errors:
        print(f"error: {error}", file=sys.stderr)
    if not errors:
        print(f"{OUTPUT.name}: {len(config['components'])} components")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())

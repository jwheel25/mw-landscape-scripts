#!/usr/bin/env python3
"""Validate scripts/ layout, naming convention, and metadata sidecars.

Run from the repo root: python3 tools/validate_scripts.py
Exits non-zero (and prints every problem found) if anything is wrong.
"""
import sys
from pathlib import Path

import yaml

SCRIPTS_DIR = Path(__file__).resolve().parent.parent / "scripts"

CATEGORY_PREFIXES = {
    "enrollment": "enrollment-",
    "install": "install-",
    "uninstall": "uninstall-",
    "config": "config-",
    "maintenance": "maintenance-",
}

REQUIRED_META_FIELDS = ["title", "description", "time_limit", "username", "tags", "enabled"]

IGNORED_NAMES = {"README.md"}


def iter_category_dirs():
    for name, prefix in CATEGORY_PREFIXES.items():
        category_dir = SCRIPTS_DIR / name
        if category_dir.is_dir():
            yield category_dir, prefix


def main() -> int:
    errors: list[str] = []

    if not SCRIPTS_DIR.is_dir():
        print(f"ERROR: {SCRIPTS_DIR} does not exist")
        return 1

    known_category_names = set(CATEGORY_PREFIXES)
    for entry in SCRIPTS_DIR.iterdir():
        if entry.is_dir() and entry.name not in known_category_names:
            errors.append(
                f"Unknown category folder '{entry.name}' — add it to "
                f"CATEGORY_PREFIXES in tools/validate_scripts.py if intentional."
            )

    for category_dir, prefix in iter_category_dirs():
        script_files = {}
        meta_files = {}

        for entry in category_dir.iterdir():
            if entry.name in IGNORED_NAMES or entry.is_dir():
                continue
            if entry.name.endswith(".meta.yaml"):
                meta_files[entry.name[: -len(".meta.yaml")]] = entry
            else:
                script_files[entry.stem] = entry

        for stem, script_path in script_files.items():
            if not script_path.name.startswith(prefix):
                errors.append(
                    f"{script_path}: filename must start with '{prefix}' "
                    f"to match its folder ({category_dir.name}/)."
                )

            first_line = script_path.read_text(errors="ignore").splitlines()[:1]
            if not first_line or not first_line[0].startswith("#!"):
                errors.append(f"{script_path}: missing a shebang line (e.g. '#!/bin/bash').")

            meta_path = meta_files.get(stem)
            if meta_path is None:
                errors.append(
                    f"{script_path}: missing sidecar metadata file "
                    f"'{script_path.stem}.meta.yaml'."
                )
                continue

            try:
                meta = yaml.safe_load(meta_path.read_text()) or {}
            except yaml.YAMLError as exc:
                errors.append(f"{meta_path}: invalid YAML — {exc}")
                continue

            missing = [f for f in REQUIRED_META_FIELDS if f not in meta]
            if missing:
                errors.append(f"{meta_path}: missing required field(s): {', '.join(missing)}")

        orphan_meta = set(meta_files) - set(script_files)
        for stem in orphan_meta:
            errors.append(
                f"{meta_files[stem]}: metadata sidecar has no matching script file."
            )

    if errors:
        print(f"Found {len(errors)} problem(s):\n")
        for err in errors:
            print(f"  - {err}")
        return 1

    print("All scripts valid.")
    return 0


if __name__ == "__main__":
    sys.exit(main())

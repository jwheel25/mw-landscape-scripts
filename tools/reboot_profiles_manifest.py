#!/usr/bin/env python3
"""Generate terraform/.generated/reboot_profiles.json from reboot-profiles/
for Terraform to consume via jsondecode(file(...)) — see
terraform/reboot_profiles.tf.

Run from the repo root: python3 tools/reboot_profiles_manifest.py

Unlike scripts/ (tools/terraform_manifest.py), reboot profiles carry no
secrets, so nothing here needs to stay out of git — this script exists only
to apply the same per-environment title prefix as scripts (reusing the
SCRIPT_TITLE_PREFIX env var; reboot profiles share the same Landscape
account/title namespace as scripts in development and test) and to fill in
each field's documented default, since restapi_object sends `data` verbatim
and Landscape would otherwise see an explicit `null` instead of a default.
"""
import json
import os
import sys
from pathlib import Path

import yaml

PROFILES_DIR = Path(__file__).resolve().parent.parent / "reboot-profiles"
OUTPUT_PATH = Path(__file__).resolve().parent.parent / "terraform" / ".generated" / "reboot_profiles.json"

DEFAULTS = {
    "at_minute": 0,
    "all_computers": False,
    "deliver_within": 1,
    "deliver_delay_window": 0,
    "access_group": "global",
    "tags": [],
}


def load_profiles():
    for profile_path in sorted(PROFILES_DIR.glob("*.yaml")):
        meta = yaml.safe_load(profile_path.read_text()) or {}
        if not meta.get("enabled", True):
            continue
        for key in ("title", "on_days", "at_hour"):
            if key not in meta:
                raise SystemExit(f"ERROR: {profile_path} is missing required field {key!r}")
        yield meta


def build_profile_entry(meta: dict, title_prefix: str) -> dict:
    entry = {**DEFAULTS, **meta}
    entry["title"] = title_prefix + meta["title"]
    entry.pop("enabled", None)
    return entry


def main() -> int:
    title_prefix = os.environ.get("SCRIPT_TITLE_PREFIX", "")

    profiles = [build_profile_entry(meta, title_prefix) for meta in load_profiles()]

    OUTPUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT_PATH.write_text(json.dumps({"profiles": profiles}, indent=2))
    print(f"wrote {OUTPUT_PATH} ({len(profiles)} reboot profile(s))")
    return 0


if __name__ == "__main__":
    sys.exit(main())

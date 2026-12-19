#!/usr/bin/env python3
"""Generate terraform/.generated/upgrade_profiles.json from upgrade-profiles/
for Terraform to consume via jsondecode(file(...)) — see
terraform/upgrade_profiles.tf.

Run from the repo root: python3 tools/upgrade_profiles_manifest.py

Like reboot-profiles/ (tools/reboot_profiles_manifest.py), carries no
secrets, so nothing here needs to stay out of git — this exists only to
apply the same per-environment title prefix as scripts, to both the
profile's own title AND script_title, since the latter must match a key in
scripts.tf's `local.scripts` map, which is keyed by the already-prefixed
title tools/terraform_manifest.py wrote into manifest.json.
"""
import json
import os
import sys
from pathlib import Path

import yaml

PROFILES_DIR = Path(__file__).resolve().parent.parent / "upgrade-profiles"
OUTPUT_PATH = Path(__file__).resolve().parent.parent / "terraform" / ".generated" / "upgrade_profiles.json"

DEFAULTS = {
    "all_computers": False,
    "tags": [],
}

TRIGGER_DEFAULTS = {
    "interval": None,
    "start_after": None,
    "event_type": None,
    "timestamp": None,
}


def load_profiles():
    for profile_path in sorted(PROFILES_DIR.glob("*.yaml")):
        meta = yaml.safe_load(profile_path.read_text()) or {}
        if not meta.get("enabled", True):
            continue
        for key in ("title", "script_title", "time_limit", "username", "trigger"):
            if key not in meta:
                raise SystemExit(f"ERROR: {profile_path} is missing required field {key!r}")
        if "type" not in meta["trigger"]:
            raise SystemExit(f"ERROR: {profile_path}'s trigger is missing required field 'type'")
        yield meta


def build_profile_entry(meta: dict, title_prefix: str) -> dict:
    entry = {**DEFAULTS, **meta}
    entry["title"] = title_prefix + meta["title"]
    entry["script_title"] = title_prefix + meta["script_title"]
    entry["trigger"] = {**TRIGGER_DEFAULTS, **meta["trigger"]}
    entry.pop("enabled", None)
    return entry


def main() -> int:
    title_prefix = os.environ.get("SCRIPT_TITLE_PREFIX", "")

    profiles = [build_profile_entry(meta, title_prefix) for meta in load_profiles()]

    OUTPUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT_PATH.write_text(json.dumps({"profiles": profiles}, indent=2))
    print(f"wrote {OUTPUT_PATH} ({len(profiles)} upgrade profile(s))")
    return 0


if __name__ == "__main__":
    sys.exit(main())

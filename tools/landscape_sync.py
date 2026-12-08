#!/usr/bin/env python3
"""Push every enabled script under scripts/ to Landscape as a script profile.

Required environment variables:
  LANDSCAPE_API_URI     e.g. https://landscape.example.org/api
  LANDSCAPE_API_KEY
  LANDSCAPE_API_SECRET

Runs a full sync (create-if-missing, update-if-existing) keyed on the script
title in its .meta.yaml sidecar, so it is safe to re-run.

NOTE: this calls the Landscape API's script-profile actions
(CreateScriptProfile / GetScriptProfiles / EditScriptProfile). Parameter
names can vary by Landscape server version — verify against
https://<your-landscape-server>/api/docs and adjust create_or_update_profile()
below if your server's API differs.

Secret substitution: a script may contain a token like
__SECRET:TENABLE_LINKING_KEY__, which gets replaced with the value of the
TENABLE_LINKING_KEY environment variable (set as a GitHub Actions secret,
scoped per environment) before the script is pushed to Landscape. The sync
fails if a token's environment variable isn't set, so a real secret never
needs to be committed to this repo.
"""
import os
import re
import sys
from pathlib import Path

import yaml
from landscape_api.base import API, HTTPError

SCRIPTS_DIR = Path(__file__).resolve().parent.parent / "scripts"
SECRET_TOKEN_RE = re.compile(r"__SECRET:([A-Z0-9_]+)__")


def substitute_secrets(code: str, script_path: Path) -> str:
    def replace(match: "re.Match[str]") -> str:
        env_var = match.group(1)
        value = os.environ.get(env_var)
        if value is None:
            raise SystemExit(
                f"ERROR: {script_path} references __SECRET:{env_var}__ but "
                f"the {env_var} environment variable is not set."
            )
        return value

    return SECRET_TOKEN_RE.sub(replace, code)


def load_scripts():
    for category_dir in sorted(SCRIPTS_DIR.iterdir()):
        if not category_dir.is_dir():
            continue
        for meta_path in sorted(category_dir.glob("*.meta.yaml")):
            script_path = category_dir / (meta_path.name[: -len(".meta.yaml")])
            # find the real script file regardless of extension
            candidates = [p for p in category_dir.iterdir()
                          if p.stem == meta_path.name[: -len(".meta.yaml")] and p != meta_path]
            if not candidates:
                continue
            script_path = candidates[0]
            meta = yaml.safe_load(meta_path.read_text()) or {}
            if not meta.get("enabled", True):
                continue
            yield script_path, meta


def create_or_update_profile(api: API, script_path: Path, meta: dict):
    code = substitute_secrets(script_path.read_text(), script_path)
    title = meta["title"]

    existing = api.get_script_profiles(title=title)
    if existing:
        profile_id = existing[0]["id"]
        api.edit_script_profile(
            script_profile_id=profile_id,
            title=title,
            description=meta.get("description", ""),
            code=code,
            time_limit=meta.get("time_limit", 300),
            username=meta.get("username", "root"),
            access_group_names=meta.get("tags", []),
        )
        print(f"updated: {title} (id={profile_id})")
    else:
        api.create_script_profile(
            title=title,
            description=meta.get("description", ""),
            code=code,
            time_limit=meta.get("time_limit", 300),
            username=meta.get("username", "root"),
            access_group_names=meta.get("tags", []),
        )
        print(f"created: {title}")


def main() -> int:
    uri = os.environ.get("LANDSCAPE_API_URI")
    key = os.environ.get("LANDSCAPE_API_KEY")
    secret = os.environ.get("LANDSCAPE_API_SECRET")
    if not all([uri, key, secret]):
        print("ERROR: LANDSCAPE_API_URI, LANDSCAPE_API_KEY, LANDSCAPE_API_SECRET must be set")
        return 1

    api = API(uri=uri, key=key, secret=secret)

    failures = 0
    for script_path, meta in load_scripts():
        try:
            create_or_update_profile(api, script_path, meta)
        except HTTPError as exc:
            failures += 1
            print(f"FAILED: {script_path} — {exc}")

    if failures:
        print(f"\n{failures} script(s) failed to sync.")
        return 1

    print("\nSync complete.")
    return 0


if __name__ == "__main__":
    sys.exit(main())

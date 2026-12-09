#!/usr/bin/env python3
"""Push every enabled script under scripts/ to Landscape as a stored Script.

Required environment variables:
  LANDSCAPE_API_URI     e.g. https://landscape.example.org/api
  LANDSCAPE_API_KEY
  LANDSCAPE_API_SECRET

Runs a full sync (create-if-missing, update-if-existing) keyed on the script
title in its .meta.yaml sidecar, so it is safe to re-run.

This only keeps each script's stored code/title/time_limit/username/
access_group in sync in Landscape (CreateScript / GetScripts / EditScript —
there is no "ScriptProfile" concept in the Landscape API). It does NOT make a
script run automatically on any machines: Landscape has no persistent
"run on matching tags" object at this API level, only ExecuteScript (run now,
or once via deliver_after, against a computer-search query). Actually
running a script against machines is a separate, deliberate action — do it
from the Landscape UI, or script an ExecuteScript call if you want scheduled
runs.

Secret substitution: a script may contain a token like
__SECRET:TENABLE_LINKING_KEY__, which gets replaced with the value of the
TENABLE_LINKING_KEY environment variable (set as a GitHub Actions secret,
scoped per environment) before the script is pushed to Landscape. The sync
fails if a token's environment variable isn't set, so a real secret never
needs to be committed to this repo.
"""
import contextlib
import os
import re
import sys
import tempfile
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


@contextlib.contextmanager
def code_file(code: str):
    """The API's `code` parameter is type "data": the client opens the path
    you pass it and reads+base64-encodes the file itself, it does not accept
    raw string content directly."""
    fd, path = tempfile.mkstemp(suffix=".sh")
    try:
        with os.fdopen(fd, "w", newline="") as f:
            f.write(code)
        yield path
    finally:
        os.remove(path)


def create_or_update_script(api: API, existing_by_title: dict, script_path: Path, meta: dict):
    code = substitute_secrets(script_path.read_text(), script_path)
    title = meta["title"]
    access_group = meta.get("access_group")

    with code_file(code) as path:
        existing = existing_by_title.get(title)
        if existing:
            script_id = existing["id"]
            api.edit_script(
                script_id=script_id,
                title=title,
                code=path,
                time_limit=meta.get("time_limit", 300),
                username=meta.get("username", "root"),
            )
            print(f"updated: {title} (id={script_id})")
        else:
            kwargs = dict(
                title=title,
                code=path,
                time_limit=meta.get("time_limit", 300),
                username=meta.get("username", "root"),
            )
            if access_group:
                kwargs["access_group"] = access_group
            api.create_script(**kwargs)
            print(f"created: {title}")


def main() -> int:
    uri = os.environ.get("LANDSCAPE_API_URI")
    access_key = os.environ.get("LANDSCAPE_API_KEY")
    secret_key = os.environ.get("LANDSCAPE_API_SECRET")
    if not all([uri, access_key, secret_key]):
        print("ERROR: LANDSCAPE_API_URI, LANDSCAPE_API_KEY, LANDSCAPE_API_SECRET must be set")
        return 1

    api = API(uri=uri, access_key=access_key, secret_key=secret_key)

    # GetScripts has no title filter, so fetch once and look up locally.
    existing_by_title = {s["title"]: s for s in api.get_scripts(limit=1000)}

    failures = 0
    for script_path, meta in load_scripts():
        try:
            create_or_update_script(api, existing_by_title, script_path, meta)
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

#!/usr/bin/env python3
"""Import pre-existing Landscape scripts into Terraform state before apply.

The `landscape_script_v2` resource's Create call fails outright — "Script
with specified title is already present" — if a script with that title
already exists in Landscape but isn't tracked in Terraform state yet. That
happens any time state is lost, out of date, or a previous apply partially
succeeded before failing. Rather than erroring, find any manifest script
that already exists in Landscape and `terraform import` it first, so the
next `terraform plan`/`apply` treats it as an in-place update (or a no-op,
if nothing changed) instead of a doomed create.

This uses the legacy action API (same one the old landscape_sync.py used)
purely to list existing scripts and resolve title -> id, since the
Terraform provider itself has no way to look up a script by title (its
`landscape_script_v2` data source only reads by id). `terraform import`
itself still goes through the provider, so LANDSCAPE_BASE_URL /
LANDSCAPE_ACCESS_KEY / LANDSCAPE_SECRET_KEY (read by the provider block)
must already be set in the environment, same as for `terraform apply`.

Required environment variables:
  LANDSCAPE_API_URI     e.g. https://landscape.example.org/api
  LANDSCAPE_API_KEY
  LANDSCAPE_API_SECRET
"""
import json
import os
import subprocess
import sys
from pathlib import Path

from landscape_api.base import API

TERRAFORM_DIR = Path(__file__).resolve().parent.parent / "terraform"
MANIFEST_PATH = TERRAFORM_DIR / ".generated" / "manifest.json"
RESOURCE_ADDRESS = "landscape_script_v2.this"


def state_addresses() -> "set[str]":
    result = subprocess.run(
        ["terraform", "state", "list"],
        cwd=TERRAFORM_DIR,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        # Freshly initialized, empty state — nothing to parse, nothing tracked yet.
        return set()
    return set(result.stdout.splitlines())


def main() -> int:
    uri = os.environ.get("LANDSCAPE_API_URI")
    access_key = os.environ.get("LANDSCAPE_API_KEY")
    secret_key = os.environ.get("LANDSCAPE_API_SECRET")
    if not all([uri, access_key, secret_key]):
        print("ERROR: LANDSCAPE_API_URI, LANDSCAPE_API_KEY, LANDSCAPE_API_SECRET must be set")
        return 1

    manifest = json.loads(MANIFEST_PATH.read_text())
    desired_titles = {s["title"] for s in manifest["scripts"]}

    api = API(uri=uri, access_key=access_key, secret_key=secret_key)
    # GetScripts has no title filter, so fetch once and look up locally.
    existing_by_title = {s["title"]: s["id"] for s in api.get_scripts(limit=1000)}

    in_state = state_addresses()

    adopted = 0
    for title in sorted(desired_titles):
        script_id = existing_by_title.get(title)
        if script_id is None:
            continue  # not in Landscape yet — a plain `create` handles it

        address = f'{RESOURCE_ADDRESS}["{title}"]'
        if address in in_state:
            continue  # already tracked — apply will reconcile in place

        print(f"adopting: {title} (id={script_id})")
        result = subprocess.run(["terraform", "import", address, str(script_id)], cwd=TERRAFORM_DIR)
        if result.returncode != 0:
            print(f"FAILED to adopt: {title} (id={script_id})")
            return 1
        adopted += 1

    print(f"Adopted {adopted} pre-existing script(s) into Terraform state.")
    return 0


if __name__ == "__main__":
    sys.exit(main())

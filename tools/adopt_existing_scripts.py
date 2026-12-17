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

Landscape's legacy action API (GetScripts) only lists "v1" scripts — the
ones created through the old CreateScript action without script_type set.
Everything this pipeline creates is a "v2" script (script_type: "V2"),
which lives in a separate store only visible through the newer
`GET /api/v2/scripts` REST endpoint. So this logs in exactly like the
Terraform provider does (POST {base}/api/login/access-key) and lists v2
scripts directly, rather than going through the legacy API.

Required environment variables (same ones the provider block reads):
  LANDSCAPE_BASE_URL     e.g. https://landscape.example.org (no /api suffix)
  LANDSCAPE_ACCESS_KEY
  LANDSCAPE_SECRET_KEY
"""
import json
import os
import subprocess
import sys
from pathlib import Path

import requests

TERRAFORM_DIR = Path(__file__).resolve().parent.parent / "terraform"
MANIFEST_PATH = TERRAFORM_DIR / ".generated" / "manifest.json"
RESOURCE_ADDRESS = "landscape_script_v2.this"
PAGE_LIMIT = 1000


def login(base_url: str, access_key: str, secret_key: str) -> str:
    resp = requests.post(
        f"{base_url}/api/login/access-key",
        json={"access_key": access_key, "secret_key": secret_key},
        timeout=30,
    )
    resp.raise_for_status()
    return resp.json()["token"]


def list_v2_scripts(base_url: str, token: str) -> "list[dict]":
    scripts = []
    offset = 0
    headers = {"Authorization": f"Bearer {token}"}
    while True:
        resp = requests.get(
            f"{base_url}/api/v2/scripts",
            params={"script_type": "v2", "limit": PAGE_LIMIT, "offset": offset},
            headers=headers,
            timeout=30,
        )
        resp.raise_for_status()
        data = resp.json()
        scripts.extend(data["results"])
        if not data.get("next"):
            break
        offset += PAGE_LIMIT
    return scripts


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
    base_url = os.environ.get("LANDSCAPE_BASE_URL")
    access_key = os.environ.get("LANDSCAPE_ACCESS_KEY")
    secret_key = os.environ.get("LANDSCAPE_SECRET_KEY")
    if not all([base_url, access_key, secret_key]):
        print("ERROR: LANDSCAPE_BASE_URL, LANDSCAPE_ACCESS_KEY, LANDSCAPE_SECRET_KEY must be set")
        return 1

    manifest = json.loads(MANIFEST_PATH.read_text())
    desired_titles = {s["title"] for s in manifest["scripts"]}

    token = login(base_url, access_key, secret_key)
    existing_by_title = {s["title"]: s["id"] for s in list_v2_scripts(base_url, token)}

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

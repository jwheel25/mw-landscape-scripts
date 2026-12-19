#!/usr/bin/env python3
"""Print a Landscape v2 REST API bearer token to stdout.

The `landscape` Terraform provider (jansdhillon/terraform-provider-landscape)
logs itself in from LANDSCAPE_ACCESS_KEY/LANDSCAPE_SECRET_KEY. The generic
`restapi` provider (see terraform/provider.tf, terraform/reboot_profiles.tf)
has no Landscape-specific login logic at all — it just sends whatever bearer
token it's given — so CI logs in once here and passes the token through as
the TF_VAR_landscape_token environment variable.

Required environment variables:
  LANDSCAPE_BASE_URL     e.g. https://landscape.example.org (no /api suffix)
  LANDSCAPE_ACCESS_KEY
  LANDSCAPE_SECRET_KEY
"""
import os
import sys

import requests


def main() -> int:
    base_url = os.environ.get("LANDSCAPE_BASE_URL")
    access_key = os.environ.get("LANDSCAPE_ACCESS_KEY")
    secret_key = os.environ.get("LANDSCAPE_SECRET_KEY")
    if not all([base_url, access_key, secret_key]):
        print(
            "ERROR: LANDSCAPE_BASE_URL, LANDSCAPE_ACCESS_KEY, LANDSCAPE_SECRET_KEY must be set",
            file=sys.stderr,
        )
        return 1

    resp = requests.post(
        f"{base_url}/api/login/access-key",
        json={"access_key": access_key, "secret_key": secret_key},
        timeout=30,
    )
    resp.raise_for_status()
    print(resp.json()["token"])
    return 0


if __name__ == "__main__":
    sys.exit(main())

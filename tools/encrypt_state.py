#!/usr/bin/env python3
"""Encrypt/decrypt Terraform state so it can be committed to this repo
without putting real secret values (e.g. TENABLE_LINKING_KEY, once
substituted into a script's code) into git history in plaintext — Terraform
state always stores attribute values as plaintext, regardless of any
sensitivity marking on the resource schema.

Uses Fernet (AES-128-CBC + HMAC, from the `cryptography` package) with a key
read from the TF_STATE_ENCRYPTION_KEY environment variable (a GitHub Actions
secret, generated once via `Fernet.generate_key()` and never committed).

Usage:
  python3 tools/encrypt_state.py decrypt <in.tfstate.enc> <out.tfstate>
  python3 tools/encrypt_state.py encrypt <in.tfstate> <out.tfstate.enc>

Either direction silently does nothing if <src> doesn't exist — covers the
first-ever run for an environment (nothing to decrypt yet) and a failed
`terraform init`/`apply` that never got far enough to write local state
(nothing to encrypt).
"""
import os
import sys
from pathlib import Path

from cryptography.fernet import Fernet


def get_key() -> bytes:
    key = os.environ.get("TF_STATE_ENCRYPTION_KEY")
    if not key:
        raise SystemExit("ERROR: TF_STATE_ENCRYPTION_KEY environment variable is not set")
    return key.encode("ascii")


def main() -> int:
    if len(sys.argv) != 4 or sys.argv[1] not in ("encrypt", "decrypt"):
        print(__doc__)
        return 1

    mode, src, dst = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])

    if not src.exists():
        print(f"{src} doesn't exist — nothing to {mode}.")
        return 0

    fernet = Fernet(get_key())
    data = src.read_bytes()
    result = fernet.decrypt(data) if mode == "decrypt" else fernet.encrypt(data)

    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_bytes(result)
    print(f"{mode}ed {src} -> {dst}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

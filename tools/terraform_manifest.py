#!/usr/bin/env python3
"""Generate terraform/.generated/manifest.json from scripts/ for Terraform to
consume via jsondecode(file(...)) — see terraform/scripts.tf and
terraform/attachments.tf.

Run from the repo root: python3 tools/terraform_manifest.py

Never commit the output: each script's "code" already has real secrets
(e.g. __SECRET:TENABLE_LINKING_KEY__) substituted in, the same way
landscape_sync.py used to do it right before an API call. Terraform state
will carry that same plaintext value (attribute sensitivity markings don't
change what's stored in state) — see terraform/backend.tf for why state
itself gets encrypted (tools/encrypt_state.py) before it's ever committed.

Attachments: any file named "<script-name>.<ext>" sitting next to a script
is uploaded as a Landscape script attachment. The
landscape_script_v2_attachment Terraform resource's "content" is a plain
string the provider stores/returns verbatim, and Terraform's file()/
jsondecode() can't carry arbitrary binary through JSON — so every
attachment's content here is base64 text, not raw bytes, split into
<=LANDSCAPE_ATTACHMENT_CHUNK_BYTES base64 characters per piece if needed
("<name>.partNNN", zero-padded). Every script with at least one attachment
gets a few lines auto-inserted right after its shebang that pull each
attachment's part(s), in order, out of $LANDSCAPE_ATTACHMENTS (where the
Landscape client actually downloads attachments — never the script's own
working directory, see landscape-client's manager/scriptexecution.py and
attachments.py) and base64-decode them back into the original filename in
the script's cwd before anything else runs. Only bash/sh scripts support
this; a script with any other interpreter and an attachment fails instead
of guessing.

Large scripts: the Terraform provider's CreateScript call turns out to be
an HTTP GET with every field — including "code" — base64-encoded into the
query string. Past a few KB that trips the Landscape server's own URI
length limit ("414 Request-URI Too Large") — confirmed empirically: 4222
bytes of raw code succeeds, 17053 bytes doesn't. So any script whose code
exceeds MAX_INLINE_CODE_BYTES gets the same attachment treatment as a
binary installer: the whole script body is shipped as a
"<name>.main.sh" attachment, and the "code" actually pushed to Landscape
shrinks to a tiny wrapper that reassembles and execs it.

The attachment Create call is GET-based the same way, and would hit the
same URI limit for any real-sized file — tools/legacy_action_shim.py
works around that at the transport layer instead (fixing this and every
other legacy-action call the same way), so LANDSCAPE_ATTACHMENT_CHUNK_BYTES
only needs to stay under Landscape's separate (and unrelated) cap of 5
attachments per script, not the URI length limit.

Chunking itself turned out to be actively costly, not just unnecessary,
once the shim fix made it safe to raise the chunk size: a `terraform
apply` that gave install-absolute.tar.gz and install-warden.tar.gz 3-4
attachments each spent ~18.5 minutes stalled before each attachment
past the first one on the same script — every actual HTTP round trip in
the shim's own logs completed in under a millisecond, so the delay sits
somewhere between the provider/Landscape server, not in transport —
while scripts with a single attachment had no such stall at all. The
default below keeps every file we currently ship to exactly one
attachment; ATTACHMENT_MAX_PARTS still guards against a single file ever
growing past what one piece can hold.
"""
import base64
import json
import os
import re
import sys
from pathlib import Path

import yaml

SCRIPTS_DIR = Path(__file__).resolve().parent.parent / "scripts"
OUTPUT_PATH = Path(__file__).resolve().parent.parent / "terraform" / ".generated" / "manifest.json"
SECRET_TOKEN_RE = re.compile(r"__SECRET:([A-Z0-9_]+)__")
ATTACHMENT_MAX_PARTS = 999
# Comfortably between the largest confirmed-working inline script (4222
# raw bytes) and the smallest confirmed-failing one (17053 raw bytes) —
# see the "Large scripts" note in this module's docstring.
MAX_INLINE_CODE_BYTES = 6_000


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
            base_name = meta_path.name[: -len(".meta.yaml")]
            # find the real script file regardless of extension
            candidates = [p for p in category_dir.iterdir()
                          if p.stem == base_name and p != meta_path]
            if not candidates:
                continue
            script_path = candidates[0]
            meta = yaml.safe_load(meta_path.read_text()) or {}
            if not meta.get("enabled", True):
                continue
            attachment_paths = sorted(
                p for p in category_dir.iterdir()
                if p.name.startswith(base_name + ".")
                and p not in (script_path, meta_path)
            )
            yield script_path, meta, attachment_paths


def plan_attachment_parts(name: str, data: bytes, chunk_b64_chars: int) -> list:
    """Decide the raw byte chunk size so each base64-encoded piece stays
    under chunk_b64_chars characters, then return [(part_filename, raw_bytes)]
    pairs. A single-element list (no ".partNNN" suffix) if it fits whole."""
    raw_chunk_bytes = (chunk_b64_chars // 4) * 3  # base64 inflates by 4/3
    if len(base64.b64encode(data)) <= chunk_b64_chars:
        return [(name, data)]

    parts = []
    for idx in range(0, -(-len(data) // raw_chunk_bytes)):
        if idx >= ATTACHMENT_MAX_PARTS:
            raise SystemExit(
                f"ERROR: {name} needs more than {ATTACHMENT_MAX_PARTS} chunks "
                f"at ~{raw_chunk_bytes} raw bytes each — raise "
                f"LANDSCAPE_ATTACHMENT_CHUNK_BYTES or shrink the file."
            )
        chunk = data[idx * raw_chunk_bytes : (idx + 1) * raw_chunk_bytes]
        parts.append((f"{name}.part{idx:03d}", chunk))
    return parts


def build_reassembly_snippet(attachment_plans: dict) -> str:
    """POSIX-shell lines that pull every attachment's part(s) out of
    $LANDSCAPE_ATTACHMENTS and base64-decode them, in order, into the
    original filename in the script's cwd."""
    if not attachment_plans:
        return ""
    lines = [
        'if [ -z "${LANDSCAPE_ATTACHMENTS:-}" ]; then',
        '    echo "ERROR: this script has attachments but $LANDSCAPE_ATTACHMENTS '
        'is not set" >&2',
        "    exit 97",
        "fi",
    ]
    for original_name, part_names in attachment_plans.items():
        lines.append(f': > "{original_name}"')
        for part_name in part_names:
            lines.append(
                f'base64 --decode -- "$LANDSCAPE_ATTACHMENTS/{part_name}" '
                f'>> "{original_name}" 2>/dev/null'
            )
    return "\n".join(lines) + "\n"


def inject_reassembly(code: str, snippet: str, script_path: Path) -> str:
    """Insert the attachment-reassembly snippet, if any, right after the
    shebang line."""
    if not snippet:
        return code
    lines = code.splitlines(keepends=True)
    if not lines or not lines[0].startswith("#!"):
        raise SystemExit(f"ERROR: {script_path} is missing a shebang line.")
    shebang = lines[0].rstrip("\n")
    if "bash" not in shebang and "/sh" not in shebang:
        raise SystemExit(
            f"ERROR: {script_path} has an attachment, but automatic "
            f"reassembly injection only supports bash/sh scripts "
            f"(shebang: {shebang!r})."
        )
    rest = "".join(lines[1:])
    return shebang + "\n" + snippet + rest


def wrap_large_code(code: str, script_path: Path, chunk_b64_chars: int) -> tuple:
    """If code is too large for Landscape's GET-based CreateScript call
    (see the "Large scripts" docstring note), ship it as a
    "<name>.main.sh" attachment instead and return a small wrapper that
    reassembles and execs it in its place."""
    if len(code.encode()) <= MAX_INLINE_CODE_BYTES:
        return code, []

    main_name = f"{script_path.stem}.main.sh"
    parts = plan_attachment_parts(main_name, code.encode(), chunk_b64_chars)
    snippet = build_reassembly_snippet({main_name: [name for name, _ in parts]})
    wrapper = (
        "#!/bin/bash\n"
        + snippet
        + f'chmod +x -- "{main_name}"\n'
        + f'exec "./{main_name}"\n'
    )
    extra_attachments = [
        {"filename": part_name, "content_base64": base64.b64encode(chunk).decode("ascii")}
        for part_name, chunk in parts
    ]
    return wrapper, extra_attachments


def build_script_entry(script_path: Path, meta: dict, attachment_paths: list, chunk_b64_chars: int, title_prefix: str) -> dict:
    attachment_plans = {}
    attachments = []
    for attachment_path in attachment_paths:
        parts = plan_attachment_parts(attachment_path.name, attachment_path.read_bytes(), chunk_b64_chars)
        attachment_plans[attachment_path.name] = [name for name, _ in parts]
        for part_name, raw_chunk in parts:
            attachments.append({
                "filename": part_name,
                "content_base64": base64.b64encode(raw_chunk).decode("ascii"),
            })

    snippet = build_reassembly_snippet(attachment_plans)
    code = substitute_secrets(script_path.read_text(), script_path)
    code = inject_reassembly(code, snippet, script_path)
    code, extra_attachments = wrap_large_code(code, script_path, chunk_b64_chars)
    attachments.extend(extra_attachments)

    return {
        "title": title_prefix + meta["title"],
        "code": code,
        "time_limit": meta.get("time_limit", 300),
        "username": meta.get("username", "root"),
        "access_group": meta.get("access_group"),
        "attachments": attachments,
    }


def main() -> int:
    chunk_b64_chars = int(os.environ.get("LANDSCAPE_ATTACHMENT_CHUNK_BYTES", 5_000_000))
    # Lets development/test environments share a Landscape account/title
    # namespace with production without their scripts colliding on title —
    # e.g. "DEV-Install Warden" vs "TEST-Install Warden" vs "Install Warden".
    title_prefix = os.environ.get("SCRIPT_TITLE_PREFIX", "")

    scripts = []
    for script_path, meta, attachment_paths in load_scripts():
        scripts.append(build_script_entry(script_path, meta, attachment_paths, chunk_b64_chars, title_prefix))

    OUTPUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT_PATH.write_text(json.dumps({"scripts": scripts}, indent=2))
    print(f"wrote {OUTPUT_PATH} ({len(scripts)} script(s))")
    return 0


if __name__ == "__main__":
    sys.exit(main())

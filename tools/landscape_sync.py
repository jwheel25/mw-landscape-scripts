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

Attachments: any file named "<script-name>.<ext>" sitting next to a script
(e.g. install-warden.sh + install-warden.tar.gz) is uploaded as a Landscape
script attachment. Landscape rejects attachments over a per-file size cap,
so any attachment larger than LANDSCAPE_ATTACHMENT_CHUNK_BYTES (default
500,000 bytes) is split into "<name>.partNNN" pieces before upload. The
Landscape client never places attachments in the script's own working
directory (split or not) — it downloads them into a separate temp dir and
points the script at it via $LANDSCAPE_ATTACHMENTS. So the copy of the
script pushed to Landscape (never the file in this repo) gets a few lines
auto-inserted right after its shebang that `cat` each attachment's part(s)
out of $LANDSCAPE_ATTACHMENTS into the original filename in the script's
cwd, before anything else runs. Only bash/sh scripts support this (the
injected code is POSIX shell); a script with any other interpreter and an
attachment fails the sync instead of guessing. Since there's no "replace
attachment in place" API call, every sync removes and recreates the
attachments it's about to upload (and any stale .partNNN siblings it can
positively identify as belonging to the same source file) first.

Pruning: every script this tool pushes gets a hidden "managed-by:
mw-landscape-scripts" marker comment injected right after its shebang. On
each run, any Landscape script carrying that marker whose title no longer
matches a script file in this repo gets deleted — this is what lets
deleting a script file from the repo actually remove it from Landscape.
Disabling a script (enabled: false) does NOT delete it, only skips
updating it; deletion only follows removing the files from the repo.
Scripts without the marker (created by hand in the Landscape UI, or by
anything else) are never touched by this.
"""
import contextlib
import os
import re
import shutil
import sys
import tempfile
from pathlib import Path

import yaml
from landscape_api.base import API, HTTPError

SCRIPTS_DIR = Path(__file__).resolve().parent.parent / "scripts"
SECRET_TOKEN_RE = re.compile(r"__SECRET:([A-Z0-9_]+)__")
ATTACHMENT_MAX_PARTS = 999
MANAGED_MARKER = "managed-by: mw-landscape-scripts"
MARKER_LINE = (
    f"# {MANAGED_MARKER} — do not edit this script directly in Landscape; "
    f"a scheduled sync overwrites it from the repo, or deletes it if it's "
    f"removed from the repo.\n"
)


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


def all_repo_titles() -> "set[str]":
    """Every script title defined in the repo, enabled or not — used to scope
    pruning to scripts whose *file* was removed, not just disabled."""
    titles = set()
    for category_dir in sorted(SCRIPTS_DIR.iterdir()):
        if not category_dir.is_dir():
            continue
        for meta_path in sorted(category_dir.glob("*.meta.yaml")):
            meta = yaml.safe_load(meta_path.read_text()) or {}
            if "title" in meta:
                titles.add(meta["title"])
    return titles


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


@contextlib.contextmanager
def attachment_targets(path: Path, chunk_bytes: int):
    """Yield the list of file paths to actually upload for `path`: the file
    itself if it fits under chunk_bytes, otherwise temp "<name>.partNNN"
    pieces (numbered from 0, zero-padded to sort/reassemble correctly)."""
    size = path.stat().st_size
    if size <= chunk_bytes:
        yield [path]
        return

    tmpdir = tempfile.mkdtemp(prefix="landscape_chunks_")
    try:
        chunks = []
        with open(path, "rb") as f:
            idx = 0
            while True:
                data = f.read(chunk_bytes)
                if not data:
                    break
                if idx >= ATTACHMENT_MAX_PARTS:
                    raise SystemExit(
                        f"ERROR: {path} needs more than {ATTACHMENT_MAX_PARTS} "
                        f"chunks at {chunk_bytes} bytes each — raise "
                        f"LANDSCAPE_ATTACHMENT_CHUNK_BYTES or shrink the file."
                    )
                chunk_path = Path(tmpdir) / f"{path.name}.part{idx:03d}"
                chunk_path.write_bytes(data)
                chunks.append(chunk_path)
                idx += 1
        yield chunks
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


def plan_attachment_targets(attachment_paths: list, chunk_bytes: int) -> dict:
    """Decide the target filenames for each attachment without touching disk
    yet: [path.name] if it fits under chunk_bytes, otherwise the exact
    "<name>.partNNN" filenames it will be split into. Computed up front so
    the script's code can be rewritten to reference these exact names before
    anything is actually uploaded."""
    plan = {}
    for path in attachment_paths:
        size = path.stat().st_size
        if size <= chunk_bytes:
            plan[path] = [path.name]
            continue
        n_parts = -(-size // chunk_bytes)  # ceil division
        if n_parts > ATTACHMENT_MAX_PARTS:
            raise SystemExit(
                f"ERROR: {path} needs {n_parts} chunks at {chunk_bytes} bytes "
                f"each, over the {ATTACHMENT_MAX_PARTS} limit — raise "
                f"LANDSCAPE_ATTACHMENT_CHUNK_BYTES or shrink the file."
            )
        plan[path] = [f"{path.name}.part{i:03d}" for i in range(n_parts)]
    return plan


def build_reassembly_snippet(plan: dict) -> str:
    """POSIX-shell lines that pull every attachment out of the directory the
    Landscape client actually downloads attachments into — $LANDSCAPE_ATTACHMENTS,
    a per-run temp dir it sets as an env var on the script process (see
    landscape-client's manager/scriptexecution.py and attachments.py) — and
    `cat` each attachment's part(s), in order, into its original filename in
    the script's own working directory. Attachments are never placed in the
    script's cwd by Landscape itself, split or not, so this runs for every
    attachment, not just ones that needed splitting."""
    if not plan:
        return ""
    lines = [
        'if [ -z "${LANDSCAPE_ATTACHMENTS:-}" ]; then',
        '    echo "ERROR: this script has attachments but $LANDSCAPE_ATTACHMENTS '
        'is not set" >&2',
        "    exit 97",
        "fi",
    ]
    for path, parts in plan.items():
        quoted_parts = " ".join(f'"$LANDSCAPE_ATTACHMENTS/{p}"' for p in parts)
        lines.append(f'cat -- {quoted_parts} > "{path.name}" 2>/dev/null')
    return "\n".join(lines) + "\n"


def inject_pipeline_code(code: str, snippet: str, script_path: Path) -> str:
    """Insert the ownership marker (always, any interpreter — it's just a
    '#' comment) and the attachment-reassembly snippet, if any, right after
    the shebang line."""
    lines = code.splitlines(keepends=True)
    if not lines or not lines[0].startswith("#!"):
        raise SystemExit(f"ERROR: {script_path} is missing a shebang line.")
    shebang = lines[0].rstrip("\n")
    if snippet and "bash" not in shebang and "/sh" not in shebang:
        raise SystemExit(
            f"ERROR: {script_path} has an attachment that needs splitting, "
            f"but automatic reassembly injection only supports bash/sh "
            f"scripts (shebang: {shebang!r})."
        )
    rest = "".join(lines[1:])
    return shebang + "\n" + MARKER_LINE + snippet + rest


def existing_attachment_names(existing: dict) -> "set[str] | None":
    """Best-effort read of the attachment filenames Landscape already has for
    a script. Returns None if the field isn't present in the GetScripts
    result, so callers fall back to a narrower cleanup strategy instead of
    assuming no prior attachments exist."""
    attachments = existing.get("attachments") if existing else None
    if attachments is None:
        return None
    names = set()
    for a in attachments:
        name = a.get("filename") or a.get("name") if isinstance(a, dict) else a
        if name:
            names.add(name)
    return names


def sync_attachment(api: API, script_id: int, path: Path, chunk_bytes: int, existing_names):
    with attachment_targets(path, chunk_bytes) as targets:
        desired_names = {t.name for t in targets}

        if existing_names is not None:
            stale = {
                n for n in existing_names
                if n == path.name or n.startswith(path.name + ".part")
            } - desired_names
        else:
            stale = set()

        for name in desired_names | stale:
            try:
                api.remove_script_attachment(script_id=script_id, filename=name)
            except HTTPError:
                pass  # didn't exist yet — expected on first upload

        for target in targets:
            api.create_script_attachment(script_id=script_id, file=str(target))

        if len(targets) > 1:
            print(f"  attached: {path.name} ({len(targets)} parts)")
        else:
            print(f"  attached: {path.name}")


def get_script_id(api: API, title: str) -> int:
    for s in api.get_scripts(limit=1000):
        if s["title"] == title:
            return s["id"]
    raise RuntimeError(f"could not find script id for {title!r} right after creating it")


def create_or_update_script(
    api: API,
    existing_by_title: dict,
    script_path: Path,
    meta: dict,
    attachment_paths: list,
    chunk_bytes: int,
):
    plan = plan_attachment_targets(attachment_paths, chunk_bytes)
    snippet = build_reassembly_snippet(plan)

    code = substitute_secrets(script_path.read_text(), script_path)
    code = inject_pipeline_code(code, snippet, script_path)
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
            script_id = get_script_id(api, title) if attachment_paths else None

    existing_names = existing_attachment_names(existing) if existing else None
    for attachment_path in attachment_paths:
        sync_attachment(api, script_id, attachment_path, chunk_bytes, existing_names)


def is_pipeline_managed(api: API, script_id: int) -> bool:
    """True only if this script's stored code carries our marker comment —
    the only scripts pruning is ever allowed to delete."""
    try:
        result = api.get_script_code(script_id=script_id)
    except Exception:
        return False
    code = result.get("code") if isinstance(result, dict) else result
    return bool(code) and MANAGED_MARKER in code


def prune_removed_scripts(api: API, existing_by_title: dict, desired_titles: set) -> int:
    removed = 0
    for title, script in existing_by_title.items():
        if title in desired_titles:
            continue
        script_id = script["id"]
        if not is_pipeline_managed(api, script_id):
            continue
        try:
            api.remove_script(script_id=script_id)
            print(f"removed: {title} (id={script_id}) — no longer in the repo")
            removed += 1
        except HTTPError as exc:
            print(f"FAILED to remove: {title} (id={script_id}) — {exc}")
    return removed


def main() -> int:
    uri = os.environ.get("LANDSCAPE_API_URI")
    access_key = os.environ.get("LANDSCAPE_API_KEY")
    secret_key = os.environ.get("LANDSCAPE_API_SECRET")
    if not all([uri, access_key, secret_key]):
        print("ERROR: LANDSCAPE_API_URI, LANDSCAPE_API_KEY, LANDSCAPE_API_SECRET must be set")
        return 1

    chunk_bytes = int(os.environ.get("LANDSCAPE_ATTACHMENT_CHUNK_BYTES", 500_000))

    api = API(uri=uri, access_key=access_key, secret_key=secret_key)

    # GetScripts has no title filter, so fetch once and look up locally.
    existing_by_title = {s["title"]: s for s in api.get_scripts(limit=1000)}

    failures = 0
    for script_path, meta, attachment_paths in load_scripts():
        try:
            create_or_update_script(
                api, existing_by_title, script_path, meta, attachment_paths, chunk_bytes
            )
        except HTTPError as exc:
            failures += 1
            print(f"FAILED: {script_path} — {exc}")

    removed = prune_removed_scripts(api, existing_by_title, all_repo_titles())

    if failures:
        print(f"\n{failures} script(s) failed to sync.")
        return 1

    print(f"\nSync complete.{f' ({removed} removed)' if removed else ''}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

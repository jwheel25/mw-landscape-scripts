# Script layout and naming convention

Each Landscape script lives under `scripts/<category>/` and is paired with a
metadata sidecar of the same name with a `.meta.yaml` extension.

```
scripts/
  enrollment/
    enrollment-join-domain.sh
    enrollment-join-domain.meta.yaml
  install/
    install-chrome.sh
    install-chrome.meta.yaml
  uninstall/
  config/
  maintenance/
```

## Category prefixes

The filename must start with the category name as a prefix so the script's
purpose is clear from its name alone, e.g. `install-chrome.sh`,
`enrollment-join-domain.sh`, `uninstall-legacy-agent.ps1`,
`config-set-timezone.sh`, `maintenance-clear-temp.sh`.

| Folder         | Prefix         | Used for                                          |
|----------------|----------------|----------------------------------------------------|
| `enrollment/`  | `enrollment-`  | First-run / onboarding of a new managed machine     |
| `install/`     | `install-`     | Installing software or agents                       |
| `uninstall/`   | `uninstall-`   | Removing software or agents                         |
| `config/`      | `config-`      | Configuration changes on already-managed machines   |
| `maintenance/` | `maintenance-` | Recurring cleanup / health-check scripts            |

## Metadata sidecar (`*.meta.yaml`)

```yaml
title: "Install Chrome"            # Landscape script title (must be unique)
description: "Installs Google Chrome via the corporate repo."  # not sent to Landscape, docs only
time_limit: 300                    # seconds
username: root                    # user the script runs as on the client
access_group: null                 # optional: the single Landscape Access Group that owns this script
enabled: true                      # set to false to skip deployment without deleting the file
```

The script file itself must start with a shebang (`#!/bin/bash`,
`#!/usr/bin/env python3`, etc.) — Landscape uses it to pick the interpreter.

## How deployment works

- `tools/validate_scripts.py` runs on every pull request and checks: correct
  folder/prefix match, a shebang line, and a valid metadata sidecar for every
  script (and no orphaned sidecars).
- `tools/landscape_sync.py` runs on push to `develop` (auto) and `main`
  (after the `production` environment's required-reviewer approval), and
  creates/updates the matching stored Script in Landscape for every enabled
  script via the Landscape API (`CreateScript` / `GetScripts` / `EditScript`),
  against that environment's own Landscape server and secrets.

> **Important:** this only keeps each script's code/title/time_limit/
> username/access_group in sync in Landscape. Landscape has no persistent
> "run this on all matching machines" object at the API level — only
> `ExecuteScript` (run now, or once via `deliver_after`, against a
> computer-search query). **Pushing a script here does not make it run
> anywhere.** Actually executing it against machines is a separate, manual
> step in the Landscape UI (or a deliberately-written scheduled call), not
> something this pipeline does automatically.

## Attaching installer files (tar.gz, binaries, etc.)

Any file named `<script-name>.<ext>` sitting next to a script is uploaded as
a Landscape **script attachment**. The Landscape client does *not* put
attachments in the script's own working directory — it downloads them into a
separate per-run temp directory and points the script at it via the
`$LANDSCAPE_ATTACHMENTS` environment variable (see "you don't need to add
any reassembly code" below — this repo's tooling handles that for you). For
example:

```
scripts/install/
  install-warden.sh
  install-warden.meta.yaml
  install-warden.tar.gz        # <- uploaded as an attachment automatically
```

No extra metadata or config needed — `tools/landscape_sync.py` picks up any
file matching that naming pattern next to a script and uploads it.
`tools/validate_scripts.py` recognizes the same pattern, so an attachment
doesn't need its own shebang or `.meta.yaml` sidecar (and a file that
*doesn't* match either a script or an attachment naming pattern is flagged
as an error instead of silently ignored).

### Automatic chunking for large attachments

Landscape rejects attachments over a per-file size cap. To stay under it,
any attachment larger than 500,000 bytes (`LANDSCAPE_ATTACHMENT_CHUNK_BYTES`
to change it) is automatically split into `<filename>.partNNN` pieces
(zero-padded, numbered from 0) before upload — you don't need to pre-split
anything yourself, just commit the whole file.

**You don't need to add any reassembly code to the script either.** Every
sync run rewrites the *copy of the script it pushes to Landscape* (never the
file in this repo) to insert a few lines right after the shebang that pull
each attachment's part(s) — one part if it didn't need splitting, several if
it did — out of `$LANDSCAPE_ATTACHMENTS` and `cat` them, in order, into the
original filename in the script's working directory, before anything else
runs. This only supports bash/sh scripts — a non-shell script (e.g. a `.ps1`
or Python script) with any attachment fails the sync rather than guessing at
how to inject reassembly code for it.

## GitHub is the source of truth

Every script pushed by `tools/landscape_sync.py` gets a hidden
`# managed-by: mw-landscape-scripts` comment inserted right after its
shebang — don't remove it, and don't be surprised to see it when viewing a
script in Landscape. `.github/workflows/reconcile.yml` runs on a schedule
(not just on push) and uses that marker to decide what it's allowed to
delete: a script carrying it that no longer has matching files in this
repo gets deleted from Landscape; a script without it (created by hand in
the Landscape UI) is never touched. Deleting a script here means deleting
its `.sh`/`.ps1`/etc. and `.meta.yaml` files — setting `enabled: false`
only pauses updates, it doesn't delete anything.

## Embedding secrets in a script

Never hardcode a real credential in a script file. Instead, put a token like
`__SECRET:TENABLE_LINKING_KEY__` wherever the secret belongs in the script
body, and add a repository or environment-scoped GitHub Actions secret with
that same name (e.g. `TENABLE_LINKING_KEY`). `tools/landscape_sync.py`
substitutes every `__SECRET:<NAME>__` token with the matching environment
variable at deploy time — the real value is only ever present in the copy
pushed to Landscape, never in this repo. The sync fails loudly if a script
references a token whose environment variable isn't set, so the deploy job
also needs that secret added to its `env:` block in the relevant
`deploy-*.yml` workflow.

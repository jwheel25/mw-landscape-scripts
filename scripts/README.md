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
a Landscape **script attachment**, delivered into the script's working
directory on the endpoint when it runs. For example:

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

Because the parts land in the script's working directory under those exact
names, **the script itself needs to reassemble them before using the
original file** — add this near the top, before anything that reads the
attachment:

```bash
if ls -- "install-warden.tar.gz".part* >/dev/null 2>&1; then
    cat -- "install-warden.tar.gz".part* > "install-warden.tar.gz"
fi
```

(Zero-padded part numbers sort correctly as plain text, so the glob
reassembles them in the right order.) If the attachment never crosses the
size threshold, the parts never get created and that `if` is a no-op — safe
to leave in a script unconditionally.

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

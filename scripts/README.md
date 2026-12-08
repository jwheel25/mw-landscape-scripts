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
description: "Installs Google Chrome via the corporate repo."
time_limit: 300                    # seconds
username: root                    # user the script runs as on the client
tags: ["all-workstations"]         # Landscape access/target tags this script profile applies to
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
  creates/updates the matching Landscape script profile for every enabled
  script via the Landscape API, against that environment's own Landscape
  server and secrets.

> **Note:** `tools/landscape_sync.py` calls the Landscape API's script-profile
> actions (`CreateScriptProfile` / `GetScriptProfiles` / `EditScriptProfile`).
> Field names can differ slightly between Landscape versions — before relying
> on this in production, diff the parameters against your server's API docs
> at `https://<your-landscape-server>/api/docs` and adjust
> `tools/landscape_sync.py` if needed.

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

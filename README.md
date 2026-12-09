# mw-landscape-scripts
CI/CD hosting area for all Landscape scripts.

Scripts under `scripts/` are automatically pushed to Canonical Landscape.
There are two Landscape servers/environments, each with its own credentials,
promoted in sequence: **development** (`develop` branch) → **production**
(`main` branch). See [scripts/README.md](scripts/README.md) for the folder
layout, naming convention, and metadata format.

## Pipeline overview

### Development

1. **Open a PR** against `develop` with your script change.
2. **`validate.yml`** runs automatically: checks naming convention,
   metadata, and shellcheck.
3. **Review/approval** is required before merge — currently `@jwheel25`.
4. **Merge to `develop`** triggers **`deploy-development.yml`** immediately
   (no extra approval gate) — it runs on a self-hosted runner with network
   access to the development Landscape server and syncs every enabled
   script via the Landscape API, using the `development` environment's
   secrets.

### Promotion to production

5. Once a change has been verified in development, **open a PR from
   `develop` into `main`** to promote it. `validate.yml` rejects any PR into
   `main` whose head branch isn't `develop`, so production only ever
   receives what's already deployed in development.
6. **Review/approval** is required to merge into `main` — currently
   `@jwheel25`.
7. **Merge to `main`** triggers **`deploy-production.yml`**, which targets
   the `production` GitHub Environment. That environment has its own
   required-reviewer gate, so the job pauses for a manual approval — on top
   of the PR review — before it syncs scripts to the production Landscape
   server using the `production` environment's secrets.

## Keeping Landscape in sync with the repo, not just on push

GitHub is meant to be the single source of truth: besides deploying on
push, **`reconcile.yml`** runs on a schedule (every 30 minutes by default)
so drift introduced *directly in Landscape* — someone edits a script by
hand, deletes one, or deletes an attachment — gets corrected without
anyone having to push a commit.

- **A script missing from Landscape gets recreated.** This is just
  `tools/landscape_sync.py`'s normal create-if-missing behavior, run on a
  timer instead of only on push.
- **A script deleted from the repo gets deleted from Landscape**, but only
  if it still carries the hidden `managed-by: mw-landscape-scripts` marker
  comment that every script pushed by this pipeline has injected right
  after its shebang. A script someone created by hand directly in the
  Landscape UI never has that marker, so it's never touched — pruning only
  ever removes scripts this pipeline itself created. Disabling a script
  (`enabled: false` in its `.meta.yaml`) does **not** trigger deletion —
  only removing the script's files from the repo does.
- **Both environments reconcile through their own dedicated `*-autosync`
  environment** (`development-autosync` and `production-autosync`), not
  the `development`/`production` environments the push-triggered deploy
  workflows use — same Landscape secrets in each pair, just kept on a
  separate environment so the scheduled job stays unattended regardless of
  whatever approval rules exist (or get added later) on the push-triggered
  side. For production specifically, this matters today: a required-
  reviewer approval on every scheduled run would mean production drift
  only self-heals when someone's around to click approve, which defeats
  the point. Push-triggered promotions to `main`/`develop` are unaffected
  — this only changes which environment the unattended drift-check uses.

## One-time setup checklist

- [ ] Register a self-hosted runner (Settings → Actions → Runners) on a
      host that can reach both Landscape servers, with no other label
      conflicts (the workflows target `runs-on: self-hosted`).
- [ ] Create a Landscape API access key/secret **for each Landscape server**
      and add them as secrets scoped to the matching GitHub Environment
      (Settings → Environments → `development` / `production` → add
      environment secrets, not repo-level secrets): `LANDSCAPE_API_URI`,
      `LANDSCAPE_API_KEY`, `LANDSCAPE_API_SECRET` in each.
- [ ] Create the `development` GitHub Environment — no required reviewers
      (auto-deploys on merge).
- [ ] Create the `production` GitHub Environment with `@jwheel25` as a
      required reviewer.
- [ ] Create the `development-autosync` and `production-autosync` GitHub
      Environments — each with the same `LANDSCAPE_API_URI` /
      `LANDSCAPE_API_KEY` / `LANDSCAPE_API_SECRET` / `TENABLE_LINKING_KEY`
      secrets as their non-`-autosync` counterpart, but **no required
      reviewers** on either — used only by `reconcile.yml`'s scheduled
      jobs, kept separate so the schedule never waits on an approval.
- [ ] Branch protection on `develop`: require a PR, require a review from a
      Code Owner, require the `validate` status check.
- [ ] Branch protection on `main`: same as `develop`, plus the
      `enforce-promotion-path` status check (blocks PRs into `main` that
      don't come from `develop`), dismiss stale reviews on new commits,
      block force-pushes and deletion.

## Known limitation: new Landscape portal (v2) isn't covered by this pipeline

The development/production Landscape servers each serve two separate web
UIs: a legacy portal and a newer "v2" portal, backed by two separate script
stores on the same server (legacy API-created scripts show as "v1" and are
only visible in the legacy portal; "v2" scripts are only visible in the new
portal). This repo's CI only writes to the **legacy** store, via the
legacy API (`tools/landscape_sync.py`) — scripts it deploys will **not**
appear in the new portal's Scripts page.

This isn't a gap in our tooling — Canonical's own v2 REST API docs
(https://ubuntu.com/landscape/docs/reference/api/rest-api-endpoints/scripts/)
state that script creation and editing "must still happen through the
legacy API," and the v2 endpoint only supports listing/reading, archiving,
and redacting. Confirmed directly against our own server:
`POST /api/v2/scripts` returns `405 Method Not Allowed`. There is currently
no API path to create or update a "v2" script — only the new portal's UI
can do that.

Until Canonical adds write support to the v2 API, keeping a script visible
in both portals requires manually recreating it in the new portal's UI in
addition to letting CI deploy it through the legacy path. Revisit this
section if/when the v2 API docs change.

## Repo layout

```
scripts/            Landscape scripts, organized by category (see scripts/README.md)
tools/
  validate_scripts.py       PR-time checks (naming, metadata, shellcheck via Action)
  landscape_sync.py          Pushes scripts to Landscape
.github/
  workflows/validate.yml             Runs on every PR into develop or main
  workflows/deploy-development.yml   Runs on every push to develop
  workflows/deploy-production.yml    Runs on every push to main (production-gated)
  workflows/reconcile.yml            Runs on a schedule, reconciles both environments
  CODEOWNERS                         Required reviewers for protected paths
```

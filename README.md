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
- [ ] Branch protection on `develop`: require a PR, require a review from a
      Code Owner, require the `validate` status check.
- [ ] Branch protection on `main`: same as `develop`, plus the
      `enforce-promotion-path` status check (blocks PRs into `main` that
      don't come from `develop`), dismiss stale reviews on new commits,
      block force-pushes and deletion.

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
  CODEOWNERS                         Required reviewers for protected paths
```

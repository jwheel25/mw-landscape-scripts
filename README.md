# mw-landscape-tf
CI/CD hosting area for all Landscape scripts, managed as Terraform-defined
state rather than pushed imperatively.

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
   access to the development Landscape server, generates
   `terraform/.generated/manifest.json` from `scripts/`
   (`tools/terraform_manifest.py`), and runs `terraform apply` against the
   development Landscape server, using the `development` environment's
   secrets. If Landscape already has a script with a manifest title that
   Terraform state doesn't know about yet (lost/stale state, a prior
   partial apply), a step beforehand (`tools/adopt_existing_scripts.py`)
   finds it via the legacy API and `terraform import`s it first, so apply
   updates it in place instead of failing with "Script with specified
   title is already present."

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
   of the PR review — before it generates the manifest and runs
   `terraform apply` against the production Landscape server using the
   `production` environment's secrets.

## Keeping Landscape in sync with the repo, not just on push

GitHub is meant to be the single source of truth. This is Terraform-managed
(`terraform/`, using the
[`jansdhillon/landscape`](https://registry.terraform.io/providers/jansdhillon/landscape)
provider): every script in `scripts/` becomes a `landscape_script_v2`
resource, so `terraform apply`'s own plan/diff is what reconciles reality to
the repo — there's no custom pruning logic to maintain.

Landscape features with no dedicated resource in that provider (currently:
reboot profiles — see [reboot-profiles/README.md](reboot-profiles/README.md))
are managed the same declarative way, but through the generic
[`Mastercard/restapi`](https://registry.terraform.io/providers/Mastercard/restapi)
provider against Landscape's own v2 REST API directly
(`terraform/reboot_profiles.tf`), using a bearer token `tools/landscape_login.py`
obtains in CI. Anything Landscape exposes a stable, idempotent REST
endpoint for can be added the same way; one-shot/imperative things (e.g.
Package Change Plans, Landscape's API for ad-hoc package upgrades — not a
persistent config, so it doesn't fit Terraform's create/read/update/delete
model) can't.

Besides deploying on
push, **`reconcile.yml`** runs on a schedule (every 30 minutes by default)
so drift introduced *directly in Landscape* — someone edits a script by
hand, deletes one, or deletes an attachment — gets corrected without
anyone having to push a commit.

- **A script missing from Landscape gets recreated.** It's just a normal
  `terraform apply` create, run on a timer instead of only on push.
- **A script deleted from the repo gets deleted from Landscape.** Removing
  a script's files removes it from `terraform/.generated/manifest.json`,
  so Terraform's `for_each` no longer has that map entry and destroys the
  resource on the next apply. Disabling a script (`enabled: false` in its
  `.meta.yaml`) does **not** trigger deletion — only removing the script's
  files from the repo does.
- **Development reconciles through the same `development` environment**
  the push-triggered `deploy-development.yml` uses — no extra environment
  needed, since `development` has no required-reviewer gate to begin with.
- **Production reconciles through a separate `production-autosync`
  environment**, not the approval-gated `production` environment
  `deploy-production.yml` uses. Same production Landscape secrets, no
  required reviewers. A required-reviewer approval on every scheduled run
  would mean production drift only self-heals when someone's around to
  click approve, which defeats the point of an unattended check.
  Push-triggered promotion to `main` is unaffected — this only changes
  which environment the scheduled drift-check itself uses.
- **Every environment's job carries a `concurrency:` group** matching its
  Terraform state key (`terraform-development` / `terraform-production`),
  so a scheduled reconcile run and a push-triggered deploy for the same
  environment can never `apply` at the same time and corrupt state.

## One-time setup checklist

- [ ] Register a self-hosted runner (Settings → Actions → Runners) on a
      host that can reach both Landscape servers, with no other label
      conflicts (the workflows target `runs-on: self-hosted`).
- [ ] Create a Landscape API access key/secret **for each Landscape server**
      and add them as secrets scoped to the matching GitHub Environment
      (Settings → Environments → `development` / `production` → add
      environment secrets, not repo-level secrets): `LANDSCAPE_API_URI`,
      `LANDSCAPE_API_KEY`, `LANDSCAPE_API_SECRET` in each.
- [ ] Generate a Terraform state encryption key once —
      `python3 -c "from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())"`
      — and add it as `TF_STATE_ENCRYPTION_KEY` on each of `development`,
      `production`, and `production-autosync`. This key encrypts the
      Terraform state files committed under `terraform/state/` (see
      `terraform/backend.tf` and `tools/encrypt_state.py` for why state is
      encrypted rather than plain) — losing it means losing the ability to
      read or update existing state, so store a copy somewhere durable
      outside GitHub too (e.g. a password manager).
- [ ] Create the `development` GitHub Environment — no required reviewers
      (auto-deploys on merge).
- [ ] Create the `production` GitHub Environment with `@jwheel25` as a
      required reviewer.
- [ ] Create the `production-autosync` GitHub Environment — same
      `LANDSCAPE_API_URI` / `LANDSCAPE_API_KEY` / `LANDSCAPE_API_SECRET` /
      `TENABLE_LINKING_KEY` / `TF_STATE_ENCRYPTION_KEY` secrets as
      `production`, but **no required reviewers** — used only by
      `reconcile.yml`'s scheduled production job, so the schedule never
      waits on an approval. The scheduled development job reuses the
      existing `development` environment.
- [ ] Branch protection on `develop`: require a PR, require a review from a
      Code Owner, require the `validate` status check — **and allow the
      GitHub Actions bot to bypass this** (or exempt the `deploy-*.yml` /
      `reconcile.yml` workflows specifically), since those jobs commit the
      updated encrypted Terraform state directly back to `develop`/`main`
      after every apply (see the "Commit updated state" step in each
      workflow). Without a bypass, that push will be rejected.
- [ ] Branch protection on `main`: same as `develop`, plus the
      `enforce-promotion-path` status check (blocks PRs into `main` that
      don't come from `develop`), dismiss stale reviews on new commits,
      block force-pushes and deletion.

## Confirmed: legacy (v1) and new (v2) scripts are separate stores

The development/production Landscape servers each serve two separate web
UIs — a legacy portal and a newer "v2" portal — backed by two separate
script stores on the same server. This pipeline's `landscape_script_v2`
Terraform resource calls the legacy `CreateScript` action under the hood,
but with an added `script_type: "V2"` parameter, and that parameter does
put the script in the v2 store: it shows up in the new portal, and it's
only visible through `GET /api/v2/scripts` (JWT auth, same login the
provider itself uses), not through the legacy `GetScripts` action
(HMAC auth) — confirmed the hard way, when `tools/adopt_existing_scripts.py`
first tried listing scripts via the legacy action and silently found none
of the v2 scripts Terraform had already created. It now lists through
`GET /api/v2/scripts?script_type=v2` instead. Canonical's own v2 REST API
docs (https://ubuntu.com/landscape/docs/reference/api/rest-api-endpoints/scripts/)
still say script creation/editing "must still happen through the legacy
API" — true for writes, `POST /api/v2/scripts` itself still returns
`405 Method Not Allowed` — but reads work fine through the v2 endpoint.

## Repo layout

```
scripts/            Landscape scripts, organized by category (see scripts/README.md)
terraform/
  *.tf                      Provider, backend, and landscape_script_v2/attachment resources
  .generated/manifest.json  Generated fresh before every plan/apply, never committed
  state/*.tfstate.enc       Encrypted Terraform state, committed — see tools/encrypt_state.py
tools/
  validate_scripts.py        PR-time checks (naming, metadata, shellcheck via Action)
  terraform_manifest.py      Builds terraform/.generated/manifest.json from scripts/
  adopt_existing_scripts.py  Imports pre-existing Landscape scripts into state before apply
  encrypt_state.py           Encrypts/decrypts terraform/state/*.tfstate.enc for CI
.github/
  workflows/validate.yml             Runs on every PR into develop or main
  workflows/deploy-development.yml   Runs on every push to develop
  workflows/deploy-production.yml    Runs on every push to main (production-gated)
  workflows/reconcile.yml            Runs on a schedule, reconciles both environments
  CODEOWNERS                         Required reviewers for protected paths
```

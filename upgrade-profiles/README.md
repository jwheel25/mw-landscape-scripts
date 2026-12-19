# Upgrade profiles

Each `*.yaml` file here declares one recurring upgrade schedule — e.g. "apply security patches
daily." Landscape has no dedicated "upgrade profile" API or Terraform resource (its only
upgrade-related REST endpoint, Package Change Plans, is a one-shot create-then-execute action,
not a recurring config); the mechanism underneath is Landscape's generic `landscape_script_profile`
resource (a native resource in `jansdhillon/terraform-provider-landscape`, unlike reboot profiles —
see `../reboot-profiles/README.md`) scheduling a script from `scripts/` that does the actual
upgrade work. `tools/upgrade_profiles_manifest.py` reads every file here and writes
`terraform/.generated/upgrade_profiles.json`, which `terraform/upgrade_profiles.tf` applies.

Fields:

```yaml
title: "Upgrades | Security Only"          # required — the profile's own title
script_title: "Apply Security Updates"     # required — must match a script's meta.yaml "title" exactly
time_limit: 1800                           # required — seconds
username: root                             # required
all_computers: true                        # optional, default false
tags: []                                   # optional — target computers by tag instead of all_computers
trigger:
  type: recurring                          # required — event | recurring | one_time
  interval: "0 18 * * *"                   # required for recurring — cron expression, UTC (same convention
                                            # as reboot profiles; Landscape's docs don't state this
                                            # explicitly for script profiles, so verify after the first run)
  start_after: null                        # optional, RFC3339 — when a recurring schedule starts counting
  event_type: null                         # required for event triggers, e.g. "post_enrollment"
  timestamp: null                          # required for one_time triggers, RFC3339
```

Remove a file and the next `terraform apply` deletes that profile — same delete-on-removal
behavior as `scripts/` and `reboot-profiles/`.

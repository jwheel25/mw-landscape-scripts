# Script profiles

Each `*.yaml` file here schedules an existing script from `scripts/` to run automatically —
Landscape's `landscape_script_profile` resource (a native resource in
`jansdhillon/terraform-provider-landscape`, unlike reboot profiles — see
`../reboot-profiles/README.md`). `tools/script_profiles_manifest.py` reads every file here and
writes `terraform/.generated/script_profiles.json`, which `terraform/script_profiles.tf` applies.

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

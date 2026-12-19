# Reboot profiles

Each `*.yaml` file here declares one Landscape reboot profile. `tools/reboot_profiles_manifest.py`
reads every file in this directory and writes `terraform/.generated/reboot_profiles.json`, which
`terraform/reboot_profiles.tf` applies via the generic `restapi` Terraform provider — Landscape's
v2 REST API has full CRUD for reboot profiles (`POST`/`GET`/`PATCH`/`DELETE /api/v2/rebootprofiles`),
but no dedicated resource exists for them in `jansdhillon/terraform-provider-landscape`, which only
covers scripts, script profiles, and APT repository management.

Fields (see Canonical's reboot-profiles REST API docs for the authoritative list):

```yaml
title: "Weekly patch window reboot"      # required
on_days: [su]                            # required — mo, tu, we, th, fr, sa, su
at_hour: 3                               # required — 0-23, UTC
at_minute: 0                             # optional, default 0
all_computers: true                      # optional, default false
deliver_within: 2                        # optional, hours, default 1
deliver_delay_window: 30                 # optional, minutes, default 0
access_group: global                     # optional, default "global"
tags: []                                 # optional — target computers by tag instead of all_computers
```

Remove a file and the next `terraform apply` deletes that profile from Landscape — same
delete-on-removal behavior as `scripts/`.

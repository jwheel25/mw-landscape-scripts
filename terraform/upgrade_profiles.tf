# The manifest is generated fresh by `tools/upgrade_profiles_manifest.py`
# before every plan/apply (same pattern as scripts.tf/manifest.json) — see
# upgrade-profiles/README.md.
locals {
  upgrade_profiles_manifest = jsondecode(file("${path.module}/.generated/upgrade_profiles.json"))
  upgrade_profiles          = { for p in local.upgrade_profiles_manifest.profiles : p.title => p }
}

# Landscape has no dedicated "upgrade profile" resource, so this schedules
# the upgrade script via the generic landscape_script_profile resource — a
# native resource in jansdhillon/terraform-provider-landscape, unlike
# reboot profiles, so no generic `restapi` provider is needed here.
# script_id references the matching landscape_script_v2 resource directly,
# so Terraform's own dependency graph creates/updates the script first.
resource "landscape_script_profile" "upgrade" {
  for_each = local.upgrade_profiles

  title         = each.value.title
  script_id     = landscape_script_v2.this[each.value.script_title].id
  time_limit    = each.value.time_limit
  username      = each.value.username
  all_computers = each.value.all_computers
  tags          = each.value.tags

  trigger = {
    type        = each.value.trigger.type
    interval    = each.value.trigger.interval
    start_after = each.value.trigger.start_after
    event_type  = each.value.trigger.event_type
    timestamp   = each.value.trigger.timestamp
  }
}

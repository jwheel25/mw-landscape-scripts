# The manifest is generated fresh by `tools/script_profiles_manifest.py`
# before every plan/apply (same pattern as scripts.tf/manifest.json) — see
# script-profiles/README.md.
locals {
  script_profiles_manifest = jsondecode(file("${path.module}/.generated/script_profiles.json"))
  script_profiles          = { for p in local.script_profiles_manifest.profiles : p.title => p }
}

# Unlike reboot profiles, landscape_script_profile is a native resource in
# jansdhillon/terraform-provider-landscape — no generic `restapi` provider
# needed here. script_id references the matching landscape_script_v2
# resource directly, so Terraform's own dependency graph creates/updates
# the script first.
resource "landscape_script_profile" "this" {
  for_each = local.script_profiles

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

# The manifest is generated fresh by `tools/reboot_profiles_manifest.py`
# before every plan/apply (same pattern as scripts.tf/manifest.json) —
# reboot profiles carry no secrets, so unlike manifest.json this one could
# safely be committed, but it's still environment-specific (title prefix)
# so it's generated instead. See reboot-profiles/README.md.
locals {
  reboot_profiles_manifest = jsondecode(file("${path.module}/.generated/reboot_profiles.json"))
  reboot_profiles          = { for p in local.reboot_profiles_manifest.profiles : p.title => p }
}

# Landscape's v2 REST API has full CRUD for reboot profiles
# (POST/GET/PATCH/DELETE /api/v2/rebootprofiles), but
# jansdhillon/terraform-provider-landscape has no dedicated resource for
# them — so this uses the generic `restapi` provider instead of
# `landscape_*`. update_method is PATCH (Landscape's documented update
# verb), not the provider's PUT default. "every", "next_run", and
# "num_computers" are fields Landscape's GET response adds that never
# appear in a create/update body — ignoring them stops every subsequent
# plan from showing a permanent, meaningless diff.
resource "restapi_object" "reboot_profile" {
  for_each = local.reboot_profiles

  path              = "/v2/rebootprofiles"
  update_method     = "PATCH"
  ignore_changes_to = ["every", "next_run", "num_computers"]

  data = jsonencode({
    title                = each.value.title
    on_days              = each.value.on_days
    at_hour              = each.value.at_hour
    at_minute            = each.value.at_minute
    all_computers        = each.value.all_computers
    deliver_within       = each.value.deliver_within
    deliver_delay_window = each.value.deliver_delay_window
    access_group         = each.value.access_group
    tags                 = each.value.tags
  })
}

# The manifest is generated fresh by `tools/terraform_manifest.py` before
# every plan/apply (see terraform/README.md) — never committed, since its
# "code" fields already have real secrets (e.g. TENABLE_LINKING_KEY)
# substituted in. Reusing that Python step instead of re-deriving the same
# folder-scanning/classification/secret-substitution logic in HCL.
locals {
  manifest = jsondecode(file("${path.module}/.generated/manifest.json"))
  scripts  = { for s in local.manifest.scripts : s.title => s }
}

resource "landscape_script_v2" "this" {
  for_each = local.scripts

  title        = each.value.title
  code         = each.value.code
  time_limit   = each.value.time_limit
  username     = each.value.username
  access_group = each.value.access_group
}

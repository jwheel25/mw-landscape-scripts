# Flatten every script's attachment list into one map keyed by
# "<script title>/<attachment filename>" for for_each. Each attachment's
# "content" is already base64 text (see tools/terraform_manifest.py) — the
# provider stores/returns it verbatim, so the pushed script's own injected
# reassembly code base64-decodes it back on the endpoint. This is required
# even for attachments that didn't need chunking: Terraform's file()/jsondecode
# can't carry arbitrary binary through a JSON string otherwise.
locals {
  attachments = merge([
    for s in local.manifest.scripts : {
      for a in s.attachments : "${s.title}/${a.filename}" => merge(a, { script_title = s.title })
    }
  ]...)
}

resource "landscape_script_v2_attachment" "this" {
  for_each = local.attachments

  script_id = landscape_script_v2.this[each.value.script_title].id
  filename  = each.value.filename
  content   = each.value.content_base64
}

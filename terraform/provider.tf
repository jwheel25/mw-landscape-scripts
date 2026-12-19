# Reads LANDSCAPE_BASE_URL, LANDSCAPE_ACCESS_KEY, LANDSCAPE_SECRET_KEY from
# the environment — CI maps the existing LANDSCAPE_API_URI / LANDSCAPE_API_KEY
# / LANDSCAPE_API_SECRET secrets onto these names in the workflow's `env:`
# block, so nothing needs renaming in GitHub.
provider "landscape" {}

# Generic REST provider for Landscape v2 endpoints with no dedicated
# resource in the `landscape` provider above — see reboot_profiles.tf. This
# one has no Landscape-specific login logic, so it's handed a bearer token
# obtained separately by tools/landscape_login.py (var.landscape_token) and
# talks to Landscape directly (var.landscape_base_url), never through
# tools/legacy_action_shim.py — restapi_object sends ordinary JSON
# POST/GET/PATCH/DELETE requests, not the GET-with-huge-query-string calls
# that shim works around.
provider "restapi" {
  uri                   = "${var.landscape_base_url}/api"
  write_returns_object  = true
  create_returns_object = true
  id_attribute          = "id"
  bearer_token          = var.landscape_token
}

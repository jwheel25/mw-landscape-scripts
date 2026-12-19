# Only consumed by the generic `restapi` provider (see provider.tf,
# reboot_profiles.tf). The `landscape` provider reads LANDSCAPE_BASE_URL,
# LANDSCAPE_ACCESS_KEY, LANDSCAPE_SECRET_KEY straight from the environment
# itself, so it needs no variables here.

variable "landscape_base_url" {
  type        = string
  description = "e.g. https://landscape.example.org — same value as the LANDSCAPE_BASE_URL env var the `landscape` provider reads itself. Set via TF_VAR_landscape_base_url in CI."
}

variable "landscape_token" {
  type        = string
  sensitive   = true
  description = "Bearer token for Landscape's v2 REST API, obtained by tools/landscape_login.py. Set via TF_VAR_landscape_token in CI."
}

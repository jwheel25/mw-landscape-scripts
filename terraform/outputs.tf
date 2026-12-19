output "script_ids" {
  description = "Landscape script IDs by title — mainly for debugging `terraform plan` diffs."
  value       = { for title, s in landscape_script_v2.this : title => s.id }
}

output "reboot_profile_ids" {
  description = "Landscape reboot profile IDs by title — mainly for debugging `terraform plan` diffs."
  value       = { for title, p in restapi_object.reboot_profile : title => jsondecode(p.api_response).id }
}

output "upgrade_profile_ids" {
  description = "Landscape upgrade (script) profile IDs by title — mainly for debugging `terraform plan` diffs."
  value       = { for title, p in landscape_script_profile.upgrade : title => p.id }
}

output "script_ids" {
  description = "Landscape script IDs by title — mainly for debugging `terraform plan` diffs."
  value       = { for title, s in landscape_script_v2.this : title => s.id }
}

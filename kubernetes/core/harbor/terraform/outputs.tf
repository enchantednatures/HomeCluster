output "ghcr_registry_id" {
  description = "Harbor registry ID for the GHCR proxy registry."
  value       = harbor_registry.ghcr.registry_id
}

output "ghcr_project_id" {
  description = "Harbor project ID for the ghcr proxy-cache project."
  value       = harbor_project.ghcr.project_id
}

output "ghcr_pull_robot_full_name" {
  description = "Full Harbor name of the pull-only robot account (robot$ghcr-pull)."
  value       = harbor_robot_account.pull.full_name
}


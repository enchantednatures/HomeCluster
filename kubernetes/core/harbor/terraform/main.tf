locals {
  ghcr_dockerconfig = jsondecode(var.ghcr_dockerconfigjson)
  ghcr_credentials  = local.ghcr_dockerconfig.auths["ghcr.io"]
}

provider "harbor" {
  url      = var.harbor_url
  username = var.harbor_username
  password = var.harbor_password
}

resource "harbor_registry" "ghcr" {
  provider_name = "github"
  name          = "ghcr"
  endpoint_url  = "https://ghcr.io"
  access_id     = local.ghcr_credentials.username
  access_secret = local.ghcr_credentials.password
  insecure      = false
}

resource "harbor_project" "ghcr" {
  name                   = "ghcr"
  public                 = false
  registry_id            = harbor_registry.ghcr.registry_id
  proxy_speed_kb         = -1
  vulnerability_scanning = true
}

resource "harbor_robot_account" "pull" {
  name              = "ghcr-pull"
  description       = "Pull-only robot account for the GHCR proxy-cache project."
  level             = "system"
  secret_wo         = var.harbor_pull_robot_secret
  secret_wo_version = 1
  duration          = -1

  permissions {
    kind      = "project"
    namespace = harbor_project.ghcr.name

    access {
      action   = "pull"
      resource = "repository"
    }
  }
}

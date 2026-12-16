locals {
  ghcr_dockerconfig = jsondecode(var.ghcr_dockerconfigjson)
  ghcr_credentials  = local.ghcr_dockerconfig.auths["ghcr.io"]
}

provider "harbor" {
  url          = var.harbor_url
  username     = var.harbor_username
  password     = var.harbor_password
  robot_prefix = "robot$"
}

provider "kubernetes" {
  host                   = "https://kubernetes.default.svc"
  token                  = fileexists("/var/run/secrets/kubernetes.io/serviceaccount/token") ? file("/var/run/secrets/kubernetes.io/serviceaccount/token") : ""
  cluster_ca_certificate = fileexists("/var/run/secrets/kubernetes.io/serviceaccount/ca.crt") ? file("/var/run/secrets/kubernetes.io/serviceaccount/ca.crt") : ""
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
  name        = "ghcr-pull"
  description = "Pull-only robot account for the GHCR proxy-cache project."
  level       = "system"
  duration    = -1

  permissions {
    kind      = "project"
    namespace = harbor_project.ghcr.name

    access {
      action   = "pull"
      resource = "repository"
    }
  }
}

resource "kubernetes_secret_v1" "harbor_ghcr_pull" {
  metadata {
    name      = "harbor-ghcr-pull"
    namespace = "tofu-system"
  }

  type = "kubernetes.io/dockerconfigjson"
  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        "harbor.enchantednatures.com" = {
          username = harbor_robot_account.pull.full_name
          password = harbor_robot_account.pull.secret
          auth     = base64encode("${harbor_robot_account.pull.full_name}:${harbor_robot_account.pull.secret}")
        }
      }
    })
  }
}

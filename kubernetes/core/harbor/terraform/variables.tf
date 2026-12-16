variable "harbor_url" {
  description = "Base URL of the Harbor instance (for example, https://harbor.example.com)."
  type        = string
}

variable "harbor_username" {
  description = "Harbor username used by the provider."
  type        = string
}

variable "harbor_password" {
  description = "Harbor password used by the provider."
  type        = string
  sensitive   = true
}

variable "harbor_pull_robot_secret" {
  description = "Secret for the ghcr project-level pull-only robot account."
  type        = string
  sensitive   = true
}

variable "ghcr_dockerconfigjson" {
  description = "Decoded dockerconfigjson JSON containing credentials for ghcr.io (e.g. from the ghcr-pull Secret)."
  type        = string
  sensitive   = true
}

variable "aws_access_key" {
  description = "Access key for the S3-compatible OpenTofu state backend."
  type        = string
  sensitive   = true
}

variable "aws_secret_key" {
  description = "Secret key for the S3-compatible OpenTofu state backend."
  type        = string
  sensitive   = true
}

variable "aws_state_bucket" {
  description = "Bucket for the OpenTofu state backend."
  type        = string
}

variable "aws_state_key" {
  description = "Object key for the Harbor OpenTofu state."
  type        = string
}

variable "aws_region" {
  description = "Region for the OpenTofu state backend."
  type        = string
}

variable "aws_s3_endpoint" {
  description = "S3-compatible endpoint for the OpenTofu state backend."
  type        = string
}

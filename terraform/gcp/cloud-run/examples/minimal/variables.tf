variable "project_id" {
  description = "GCP project to deploy into."
  type        = string
}

variable "region" {
  description = "Region for Cloud Run, Cloud SQL and the network."
  type        = string
  default     = "us-central1"
}

variable "hostname" {
  description = "Public hostname, e.g. butterfly.example.com."
  type        = string
}

variable "image_repository" {
  description = "Artifact Registry image path without tag, e.g. us-central1-docker.pkg.dev/my-project/butterfly/butterfly."
  type        = string
}

variable "image_tag" {
  description = "Image tag or sha256:<digest>."
  type        = string
}

variable "create_services" {
  description = "false for the first apply; true after the migrate job succeeded."
  type        = bool
  default     = false
}

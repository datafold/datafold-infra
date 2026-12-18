terraform {
  required_version = ">= 1.11"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 7.18, < 8.0"
    }
  }

  # Configure a remote backend (gcs, s3, …) for anything beyond a trial run:
  # the state holds the database password and the encryption key.
}

provider "google" {
  project = var.project_id
  region  = var.region

  default_labels = {
    app        = "butterfly"
    managed-by = "terraform"
  }
}

module "butterfly" {
  source = "../.."
  # From another configuration:
  # source = "git::https://github.com/datafold/datafold-infra.git//terraform/gcp/cloud-run?ref=terraform-gcp-cloud-run-v0.1.0"

  project_id = var.project_id
  region     = var.region

  registry_config = {
    repository_url = var.image_repository
    tag            = var.image_tag
  }

  butterfly_config = {
    hostname        = var.hostname
    create_services = var.create_services
  }
}

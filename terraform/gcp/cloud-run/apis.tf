# Enabled once, never disabled on destroy: other workloads in the same
# project commonly depend on compute, sqladmin or secretmanager too. Set
# `enable_apis = false` when the project's APIs are managed elsewhere.
locals {
  apis = [
    "run.googleapis.com",
    "sqladmin.googleapis.com",
    "compute.googleapis.com",
    "servicenetworking.googleapis.com",
    "secretmanager.googleapis.com",
    "artifactregistry.googleapis.com",
    "iam.googleapis.com",
    "logging.googleapis.com",
  ]
}

resource "google_project_service" "this" {
  for_each = var.enable_apis ? toset(local.apis) : toset([])

  project            = local.project
  service            = each.value
  disable_on_destroy = false
}

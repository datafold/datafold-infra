terraform {
  required_version = ">= 1.11"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 7.18, < 8.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region

  default_labels = {
    app        = "butterfly"
    managed-by = "terraform"
  }
}

# A Cloud Run job, started by Cloud Scheduler, that copies the newest Datafold
# build into a repository in this project and (deploy = true) moves the
# Butterfly deployment onto it. sync.sh is what it runs; README.md has the flow.

locals {
  name = "${var.butterfly_name}-image-sync"

  # registry_config.repository_url of the Butterfly configuration.
  repository_url = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.butterfly.repository_id}/butterfly"

  # gcloud for the job's tools; sync.sh adds crane, checked against this checksum.
  cli_image     = "gcr.io/google.com/cloudsdktool/google-cloud-cli:588.0.0-slim"
  crane_version = "v0.22.1"
  crane_sha256  = "0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0"

  # The Butterfly module's runtime service account; the job acts as it to roll the services.
  butterfly_service_account = "${var.butterfly_name}-run@${var.project_id}.iam.gserviceaccount.com"
}

resource "google_project_service" "this" {
  for_each = toset([
    "artifactregistry.googleapis.com",
    "cloudscheduler.googleapis.com",
    "run.googleapis.com",
    "secretmanager.googleapis.com",
  ])

  service            = each.value
  disable_on_destroy = false
}

# ---- registry ----------------------------------------------------------------

# Mutable tags: the job moves `current`. Every build also keeps its own tag.
resource "google_artifact_registry_repository" "butterfly" {
  location      = var.region
  repository_id = var.butterfly_name
  format        = "DOCKER"
  description   = "Butterfly images, copied from Datafold by ${local.name}"

  depends_on = [google_project_service.this]
}

# Datafold's pull key: a `REPLACE_ME` placeholder Terraform never overwrites.
# Store the key with commands.set_source_key; the next run reads it.
resource "google_secret_manager_secret" "source_key" {
  secret_id = "${local.name}-source-key"

  replication {
    auto {}
  }

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "source_key" {
  secret      = google_secret_manager_secret.source_key.id
  secret_data = "REPLACE_ME"

  lifecycle {
    ignore_changes = [secret_data]
  }
}

# ---- identity ----------------------------------------------------------------

resource "google_service_account" "sync" {
  account_id   = "${var.butterfly_name}-sync"
  display_name = "Butterfly image sync"
}

resource "google_artifact_registry_repository_iam_member" "sync_writer" {
  location   = google_artifact_registry_repository.butterfly.location
  repository = google_artifact_registry_repository.butterfly.name
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${google_service_account.sync.email}"
}

resource "google_secret_manager_secret_iam_member" "sync_source_key" {
  secret_id = google_secret_manager_secret.source_key.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.sync.email}"
}

# Deploys: update and run the Butterfly jobs, services and worker pools, which
# run as the module's service account. Only once the deployment exists.
resource "google_project_iam_member" "sync_run_developer" {
  count = var.deploy ? 1 : 0

  project = var.project_id
  role    = "roles/run.developer"
  member  = "serviceAccount:${google_service_account.sync.email}"
}

resource "google_service_account_iam_member" "sync_act_as_butterfly" {
  count = var.deploy ? 1 : 0

  service_account_id = "projects/${var.project_id}/serviceAccounts/${local.butterfly_service_account}"
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.sync.email}"
}

# ---- job and schedule --------------------------------------------------------

# max_retries = 0: the next scheduled run is the retry. The timeout covers the
# migrate job's own (30 min by default) plus the rollouts.
resource "google_cloud_run_v2_job" "sync" {
  name                = local.name
  location            = var.region
  deletion_protection = false

  template {
    task_count = 1

    template {
      service_account = google_service_account.sync.email
      timeout         = "3600s"
      max_retries     = 0

      containers {
        image   = local.cli_image
        command = ["bash", "-c"]
        args    = [file("${path.module}/sync.sh")]

        dynamic "env" {
          for_each = {
            SOURCE_IMAGE   = var.source_image
            FOLLOW_TAG     = var.follow_tag
            DEST_IMAGE     = local.repository_url
            DEPLOY         = tostring(var.deploy)
            BUTTERFLY_NAME = var.butterfly_name
            CRANE_VERSION  = local.crane_version
            CRANE_SHA256   = local.crane_sha256
            PROJECT        = var.project_id
            REGION         = var.region
          }
          content {
            name  = env.key
            value = env.value
          }
        }

        env {
          name = "SOURCE_KEY"
          value_source {
            secret_key_ref {
              secret  = google_secret_manager_secret.source_key.secret_id
              version = "latest"
            }
          }
        }

        resources {
          limits = {
            cpu    = "1"
            memory = "1Gi"
          }
        }
      }
    }
  }

  depends_on = [
    google_secret_manager_secret_version.source_key,
    google_secret_manager_secret_iam_member.sync_source_key,
  ]
}

# Cloud Scheduler starts the job with the job's own service account.
resource "google_cloud_run_v2_job_iam_member" "sync_invoker" {
  location = google_cloud_run_v2_job.sync.location
  name     = google_cloud_run_v2_job.sync.name
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.sync.email}"
}

resource "google_cloud_scheduler_job" "sync" {
  name      = local.name
  region    = var.region
  schedule  = var.schedule
  time_zone = "Etc/UTC"

  retry_config {
    retry_count = 0
  }

  http_target {
    http_method = "POST"
    uri         = "https://run.googleapis.com/v2/${google_cloud_run_v2_job.sync.id}:run"

    oauth_token {
      service_account_email = google_service_account.sync.email
    }
  }

  depends_on = [google_cloud_run_v2_job_iam_member.sync_invoker]
}

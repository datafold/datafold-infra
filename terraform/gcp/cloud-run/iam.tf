# One runtime service account for every role (server, worker, migrate,
# manage): read exactly this deployment's secrets, write logs. Nothing
# cross-project — image pull rights belong to the Cloud Run service agent,
# not to this identity (variables.tf → registry_config).

resource "google_service_account" "run" {
  project      = local.project
  account_id   = "${local.name}-run"
  display_name = "Butterfly on Cloud Run (server, worker, jobs)"
  description  = "Runtime identity of the Butterfly Cloud Run services and jobs"

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_iam_member" "run" {
  for_each = local.secret_ids

  project   = local.project
  secret_id = each.value
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.run.email}"
}

resource "google_project_iam_member" "run_log_writer" {
  project = local.project
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.run.email}"
}

# ---- generated values ---------------------------------------------------------

# Fernet source for every encrypted column. Changing it makes the encrypted
# data unreadable: never destroy it, and back it up outside GCP.
resource "random_password" "db_encryption_key" {
  length  = 64
  special = false

  lifecycle {
    prevent_destroy = true
  }
}

resource "random_password" "install_password" {
  length  = 32
  special = false
}

# ---- Secret Manager ----------------------------------------------------------
#
# Ids `<name>-<key>`, automatic replication, Google-managed encryption. The
# run service account may read exactly these (iam.tf). Cloud Run resolves
# `version = "latest"` when an instance starts, so a new version needs a new
# revision of each service/pool (README → "Secrets"). Secret Manager has no
# recovery window: a destroyed secret's id is reusable at once.

resource "google_secret_manager_secret" "db_url" {
  project   = local.project
  secret_id = "${local.name}-db-url"
  labels    = var.labels

  replication {
    auto {}
  }

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "db_url" {
  secret      = google_secret_manager_secret.db_url.id
  secret_data = local.database_url
}

# The bare password, for adding the Cloud SQL instance as a data source in
# the Butterfly UI (the same value is embedded in db-url).
resource "google_secret_manager_secret" "db_password" {
  project   = local.project
  secret_id = "${local.name}-db-password"
  labels    = var.labels

  replication {
    auto {}
  }

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "db_password" {
  secret      = google_secret_manager_secret.db_password.id
  secret_data = random_password.db.result
}

resource "google_secret_manager_secret" "db_encryption_key" {
  project             = local.project
  secret_id           = "${local.name}-db-encryption-key"
  deletion_protection = true
  labels              = var.labels

  replication {
    auto {}
  }

  lifecycle {
    prevent_destroy = true
  }

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "db_encryption_key" {
  secret      = google_secret_manager_secret.db_encryption_key.id
  secret_data = random_password.db_encryption_key.result

  lifecycle {
    prevent_destroy = true
  }
}

resource "google_secret_manager_secret" "install_password" {
  project   = local.project
  secret_id = "${local.name}-install-password"
  labels    = var.labels

  replication {
    auto {}
  }

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "install_password" {
  secret      = google_secret_manager_secret.install_password.id
  secret_data = random_password.install_password.result
}

# Datafold support panel ("sudo mode", butterfly_config.sudo): Google OAuth
# client id and secret. Only created when sudo is enabled. Both start as
# `REPLACE_ME` placeholders Terraform never overwrites; add a real version
# by hand, then roll the services (README → "Secrets").
resource "google_secret_manager_secret" "sudo_google_client_id" {
  count = local.sudo_enabled ? 1 : 0

  project   = local.project
  secret_id = "${local.name}-sudo-google-client-id"
  labels    = var.labels

  replication {
    auto {}
  }

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "sudo_google_client_id" {
  count = local.sudo_enabled ? 1 : 0

  secret      = google_secret_manager_secret.sudo_google_client_id[0].id
  secret_data = "REPLACE_ME"

  lifecycle {
    ignore_changes = [secret_data]
  }
}

resource "google_secret_manager_secret" "sudo_google_client_secret" {
  count = local.sudo_enabled ? 1 : 0

  project   = local.project
  secret_id = "${local.name}-sudo-google-client-secret"
  labels    = var.labels

  replication {
    auto {}
  }

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "sudo_google_client_secret" {
  count = local.sudo_enabled ? 1 : 0

  secret      = google_secret_manager_secret.sudo_google_client_secret[0].id
  secret_data = "REPLACE_ME"

  lifecycle {
    ignore_changes = [secret_data]
  }
}

# OTLP exporter headers (otel_config.headers_secret), e.g. a vendor ingestion
# key. Same pattern as the sudo secrets: a `REPLACE_ME` placeholder Terraform
# never overwrites; add a real version by hand, then roll the services.
resource "google_secret_manager_secret" "otel_headers" {
  count = var.otel_config.headers_secret ? 1 : 0

  project   = local.project
  secret_id = "${local.name}-otel-headers"
  labels    = var.labels

  replication {
    auto {}
  }

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "otel_headers" {
  count = var.otel_config.headers_secret ? 1 : 0

  secret      = google_secret_manager_secret.otel_headers[0].id
  secret_data = "REPLACE_ME"

  lifecycle {
    ignore_changes = [secret_data]
  }
}

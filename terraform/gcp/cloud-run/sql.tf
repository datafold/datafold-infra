# Password in state on purpose: the app needs a static credential (no IAM
# database auth). No special characters, so the URL needs no
# percent-encoding.
resource "random_password" "db" {
  length  = 32
  special = false
}

# Cloud SQL blocks a deleted instance's name for about a week; the suffix
# makes a teardown + recreate possible (database_config.name_suffix).
resource "random_id" "sql" {
  count = var.database_config.name_suffix ? 1 : 0

  byte_length = 2
}

locals {
  sql_instance_name = var.database_config.name_suffix ? "${local.name}-${random_id.sql[0].hex}" : local.name
}

resource "google_sql_database_instance" "this" {
  project          = local.project
  name             = local.sql_instance_name
  region           = local.region
  database_version = var.database_config.database_version

  # Terraform-side guard; the API-side one is settings.deletion_protection_enabled.
  deletion_protection = var.database_config.deletion_protection

  settings {
    tier                  = var.database_config.tier
    edition               = var.database_config.edition
    availability_type     = var.database_config.availability_type
    disk_type             = var.database_config.disk_type
    disk_size             = var.database_config.disk_size
    disk_autoresize       = true
    disk_autoresize_limit = var.database_config.disk_autoresize_limit

    deletion_protection_enabled = var.database_config.deletion_protection
    user_labels                 = var.labels

    # Private IP only, out of the PSA range; TLS required. No managed
    # connection pooling (connection_pool_config) — DBOS needs session-level
    # advisory locks and LISTEN/NOTIFY.
    ip_configuration {
      ipv4_enabled                                  = false
      private_network                               = google_compute_network.this.id
      allocated_ip_range                            = google_compute_global_address.psa.name
      ssl_mode                                      = var.database_config.ssl_mode
      enable_private_path_for_google_cloud_services = false
    }

    backup_configuration {
      enabled                        = true
      start_time                     = var.database_config.backup_start_time
      point_in_time_recovery_enabled = var.database_config.point_in_time_recovery
      transaction_log_retention_days = var.database_config.transaction_log_retention_days

      backup_retention_settings {
        retained_backups = var.database_config.retained_backups
        retention_unit   = "COUNT"
      }
    }

    maintenance_window {
      day          = var.database_config.maintenance_day
      hour         = var.database_config.maintenance_hour
      update_track = "stable"
    }

    insights_config {
      query_insights_enabled = var.database_config.query_insights
    }

    # `uuid-ossp` (used by the DBOS system schema) needs no flag on Cloud SQL.
    dynamic "database_flags" {
      for_each = {
        max_connections                     = tostring(var.database_config.max_connections)
        idle_in_transaction_session_timeout = tostring(var.database_config.idle_in_transaction_session_timeout)
      }
      content {
        name  = database_flags.key
        value = database_flags.value
      }
    }
  }

  # The PSA peering must exist before an instance can take a private IP.
  depends_on = [google_service_networking_connection.psa]
}

# API-created users are members of cloudsqlsuperuser, so the app user can
# CREATE SCHEMA dbos / CREATE EXTENSION "uuid-ossp" in its database. ABANDON
# on delete: the instance's deletion removes them, and Postgres refuses to
# drop a role that still owns objects.
resource "google_sql_user" "this" {
  project         = local.project
  name            = var.database_config.username
  instance        = google_sql_database_instance.this.name
  password        = random_password.db.result
  deletion_policy = "ABANDON"
}

resource "google_sql_database" "this" {
  project         = local.project
  name            = var.database_config.database_name
  instance        = google_sql_database_instance.this.name
  deletion_policy = "ABANDON"
}

locals {
  database_url = "postgresql://${var.database_config.username}:${random_password.db.result}@${google_sql_database_instance.this.private_ip_address}:5432/${var.database_config.database_name}?sslmode=require"
}

# ---- generated values --------------------------------------------------------

# Fernet source for every encrypted column. Changing it makes the database
# unreadable, so it is guarded with prevent_destroy (which also blocks a
# replacement). Back it up outside AWS. README → "Teardown" for removing it.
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

# ---- Secrets Manager ---------------------------------------------------------
#
# Path `<name>/<key>`; the execution role may read exactly these (iam.tf).
# Secrets Manager's default AWS-managed key, so no kms:Decrypt grant is needed.

resource "aws_secretsmanager_secret" "db_url" {
  name                    = "${local.name}/db-url"
  description             = "DATAFOLD_DATABASE_URL — libpq URL with sslmode=require"
  recovery_window_in_days = var.secrets_config.recovery_window_in_days
  tags                    = local.tags
}

resource "aws_secretsmanager_secret_version" "db_url" {
  secret_id     = aws_secretsmanager_secret.db_url.id
  secret_string = local.database_url
}

# The bare password, for adding the RDS instance as a data source in the UI
# (the same value is embedded in db-url).
resource "aws_secretsmanager_secret" "db_password" {
  name                    = "${local.name}/db-password"
  description             = "RDS master password for ${var.database_config.username}"
  recovery_window_in_days = var.secrets_config.recovery_window_in_days
  tags                    = local.tags
}

resource "aws_secretsmanager_secret_version" "db_password" {
  secret_id     = aws_secretsmanager_secret.db_password.id
  secret_string = random_password.db.result
}

resource "aws_secretsmanager_secret" "db_encryption_key" {
  name                    = "${local.name}/db-encryption-key"
  description             = "DATAFOLD_DB_ENCRYPTION_KEY — never rotate"
  recovery_window_in_days = var.secrets_config.recovery_window_in_days
  tags                    = local.tags

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_secretsmanager_secret_version" "db_encryption_key" {
  secret_id     = aws_secretsmanager_secret.db_encryption_key.id
  secret_string = random_password.db_encryption_key.result

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_secretsmanager_secret" "install_password" {
  name                    = "${local.name}/install-password"
  description             = "DATAFOLD_INSTALL_PASSWORD for POST /setup"
  recovery_window_in_days = var.secrets_config.recovery_window_in_days
  tags                    = local.tags
}

resource "aws_secretsmanager_secret_version" "install_password" {
  secret_id     = aws_secretsmanager_secret.install_password.id
  secret_string = random_password.install_password.result
}

# ---- admin panel ("sudo mode"), opt-in ---------------------------------------
#
# Only with butterfly_config.sudo set. Google OAuth client id/secret are
# `REPLACE_ME` placeholders Terraform never overwrites; set them by hand, then
# roll the services (the ECS agent resolves secrets at task start) — the
# `commands` output has the exact calls.

resource "aws_secretsmanager_secret" "sudo_google_client_id" {
  count = local.sudo_enabled ? 1 : 0

  name                    = "${local.name}/sudo-google-client-id"
  description             = "DATAFOLD_SUDO_GOOGLE_CLIENT_ID — set by hand"
  recovery_window_in_days = var.secrets_config.recovery_window_in_days
  tags                    = local.tags
}

resource "aws_secretsmanager_secret_version" "sudo_google_client_id" {
  count = local.sudo_enabled ? 1 : 0

  secret_id     = aws_secretsmanager_secret.sudo_google_client_id[0].id
  secret_string = "REPLACE_ME"

  lifecycle {
    ignore_changes = [secret_string]
  }
}

resource "aws_secretsmanager_secret" "sudo_google_client_secret" {
  count = local.sudo_enabled ? 1 : 0

  name                    = "${local.name}/sudo-google-client-secret"
  description             = "DATAFOLD_SUDO_GOOGLE_CLIENT_SECRET — set by hand"
  recovery_window_in_days = var.secrets_config.recovery_window_in_days
  tags                    = local.tags
}

resource "aws_secretsmanager_secret_version" "sudo_google_client_secret" {
  count = local.sudo_enabled ? 1 : 0

  secret_id     = aws_secretsmanager_secret.sudo_google_client_secret[0].id
  secret_string = "REPLACE_ME"

  lifecycle {
    ignore_changes = [secret_string]
  }
}

# ---- OTLP exporter headers, opt-in --------------------------------------------
#
# Only with otel_config.headers_secret = true (e.g. a vendor ingestion key).
# A `REPLACE_ME` placeholder Terraform never overwrites: put the real
# `key=value,key=value` string in by hand (outputs.commands.set_otel_headers),
# then roll the services.
resource "aws_secretsmanager_secret" "otel_headers" {
  count = var.otel_config.headers_secret ? 1 : 0

  name                    = "${local.name}/otel-headers"
  description             = "OTEL_EXPORTER_OTLP_HEADERS — set by hand"
  recovery_window_in_days = var.secrets_config.recovery_window_in_days
  tags                    = local.tags
}

resource "aws_secretsmanager_secret_version" "otel_headers" {
  count = var.otel_config.headers_secret ? 1 : 0

  secret_id     = aws_secretsmanager_secret.otel_headers[0].id
  secret_string = "REPLACE_ME"

  lifecycle {
    ignore_changes = [secret_string]
  }
}

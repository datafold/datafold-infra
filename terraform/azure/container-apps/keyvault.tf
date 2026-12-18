resource "azurerm_key_vault" "this" {
  name                = "${local.name}-kv-${random_string.suffix.result}"
  location            = var.location
  resource_group_name = local.resource_group_name
  tenant_id           = data.azurerm_client_config.current.tenant_id
  sku_name            = "standard"

  rbac_authorization_enabled = true
  soft_delete_retention_days = var.key_vault_config.soft_delete_retention_days
  purge_protection_enabled   = var.key_vault_config.purge_protection_enabled

  # Container Apps resolves Key Vault references from the platform, so the
  # vault stays reachable over its public endpoint (access is RBAC-only).
  public_network_access_enabled = true

  tags = local.tags
}

# Whoever runs Terraform must be able to write secret values.
resource "azurerm_role_assignment" "kv_secrets_officer_deployer" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

# RBAC takes a while to propagate to the data plane; writing secrets straight
# after the assignment 403s.
resource "time_sleep" "kv_rbac_propagation" {
  create_duration = "120s"
  depends_on      = [azurerm_role_assignment.kv_secrets_officer_deployer]
}

# ---- generated secrets -------------------------------------------------------

# Fernet source for every encrypted column. Rotating it makes the database
# unreadable: never destroy, back it up outside Azure.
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

resource "azurerm_key_vault_secret" "db_url" {
  count = local.create_database ? 1 : 0

  name         = "db-url"
  key_vault_id = azurerm_key_vault.this.id
  value        = local.database_url
  content_type = "libpq URL"
  tags         = local.tags

  depends_on = [time_sleep.kv_rbac_propagation]
}

moved {
  from = azurerm_key_vault_secret.db_url
  to   = azurerm_key_vault_secret.db_url[0]
}

# database_config.create = false: the URL of the caller's database. A
# `REPLACE_ME` placeholder, set by hand (outputs.commands.set_database_url)
# before the migrate job runs. Write-only (`value_wo`): with
# `value_wo_version` set the provider stores no `value`, not even the one it
# reads back on refresh, so the hand-set URL and its password never enter
# state (`ignore_changes` would only hide the diff). Terraform writes again
# only when `value_wo_version` changes; never bump it. Same secret name, so
# the apps read `db-url` either way.
resource "azurerm_key_vault_secret" "db_url_external" {
  count = local.create_database ? 0 : 1

  name             = "db-url"
  key_vault_id     = azurerm_key_vault.this.id
  value_wo         = "REPLACE_ME"
  value_wo_version = 1
  content_type     = "libpq URL — set by hand"
  tags             = local.tags

  depends_on = [time_sleep.kv_rbac_propagation]
}

locals {
  db_url_secret_id = local.create_database ? azurerm_key_vault_secret.db_url[0].versionless_id : azurerm_key_vault_secret.db_url_external[0].versionless_id
}

resource "azurerm_key_vault_secret" "db_encryption_key" {
  name         = "db-encryption-key"
  key_vault_id = azurerm_key_vault.this.id
  value        = random_password.db_encryption_key.result
  content_type = "DATAFOLD_DB_ENCRYPTION_KEY — never rotate"
  tags         = local.tags

  depends_on = [time_sleep.kv_rbac_propagation]

  lifecycle {
    prevent_destroy = true
  }
}

resource "azurerm_key_vault_secret" "install_password" {
  name         = "install-password"
  key_vault_id = azurerm_key_vault.this.id
  value        = random_password.install_password.result
  content_type = "DATAFOLD_INSTALL_PASSWORD for POST /setup"
  tags         = local.tags

  depends_on = [time_sleep.kv_rbac_propagation]
}

# Admin panel ("sudo mode", butterfly_config.sudo): Google OAuth client. Both
# are `REPLACE_ME` placeholders Terraform never overwrites; set them by hand
# (`az keyvault secret set`), then restart the revisions (Key Vault references
# resolve at replica start). The allow-list is plain config.
resource "azurerm_key_vault_secret" "sudo_google_client_id" {
  count = local.sudo_enabled ? 1 : 0

  name         = "sudo-google-client-id"
  key_vault_id = azurerm_key_vault.this.id
  value        = "REPLACE_ME"
  content_type = "DATAFOLD_SUDO_GOOGLE_CLIENT_ID — set by hand"
  tags         = local.tags

  depends_on = [time_sleep.kv_rbac_propagation]

  lifecycle {
    ignore_changes = [value]
  }
}

resource "azurerm_key_vault_secret" "sudo_google_client_secret" {
  count = local.sudo_enabled ? 1 : 0

  name         = "sudo-google-client-secret"
  key_vault_id = azurerm_key_vault.this.id
  value        = "REPLACE_ME"
  content_type = "DATAFOLD_SUDO_GOOGLE_CLIENT_SECRET — set by hand"
  tags         = local.tags

  depends_on = [time_sleep.kv_rbac_propagation]

  lifecycle {
    ignore_changes = [value]
  }
}

# OTLP exporter headers (otel_config.headers_secret), e.g. a vendor ingestion
# key. A `REPLACE_ME` placeholder Terraform never overwrites; set it by hand
# (outputs.commands.set_otel_headers), then restart the revisions.
resource "azurerm_key_vault_secret" "otel_headers" {
  count = var.otel_config.headers_secret ? 1 : 0

  name         = "otel-headers"
  key_vault_id = azurerm_key_vault.this.id
  value        = "REPLACE_ME"
  content_type = "OTEL_EXPORTER_OTLP_HEADERS — set by hand"
  tags         = local.tags

  depends_on = [time_sleep.kv_rbac_propagation]

  lifecycle {
    ignore_changes = [value]
  }
}

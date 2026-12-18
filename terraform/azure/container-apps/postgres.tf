# Password in state on purpose: the app needs a static credential (no token
# auth, no rotation). No specials so the URL needs no encoding.
resource "random_password" "db" {
  count = local.create_database ? 1 : 0

  length  = 32
  special = false
}

resource "azurerm_postgresql_flexible_server" "this" {
  count = local.create_database ? 1 : 0

  name                = "${local.name}-pg-${random_string.suffix.result}"
  location            = var.location
  resource_group_name = local.resource_group_name

  version  = var.database_config.version
  sku_name = var.database_config.sku_name

  storage_mb        = var.database_config.storage_mb
  auto_grow_enabled = var.database_config.auto_grow_enabled

  backup_retention_days        = var.database_config.backup_retention_days
  geo_redundant_backup_enabled = var.database_config.geo_redundant_backup_enabled
  zone                         = var.database_config.zone

  dynamic "high_availability" {
    for_each = var.database_config.high_availability == null ? [] : [var.database_config.high_availability]
    content {
      mode                      = high_availability.value.mode
      standby_availability_zone = high_availability.value.standby_availability_zone
    }
  }

  administrator_login    = var.database_config.administrator_login
  administrator_password = random_password.db[0].result

  authentication {
    password_auth_enabled         = true
    active_directory_auth_enabled = false
  }

  # VNet integration: delegated subnet + private DNS zone, no public endpoint.
  # Either the module's own (network.tf) or, with network_config.create =
  # false, the caller's; the server registers its A record in that zone.
  delegated_subnet_id           = local.postgres_subnet_id
  private_dns_zone_id           = local.postgres_private_dns_zone_id
  public_network_access_enabled = false

  tags = local.tags

  # Empty with network_config.create = false: the caller's zone is linked already.
  depends_on = [azurerm_private_dns_zone_virtual_network_link.postgres]

  lifecycle {
    # Holds every workflow and every encrypted credential. A literal guard:
    # README → "Destroying" for the deliberate teardown path.
    prevent_destroy = true
    # The platform may move the server (and the HA standby) between zones on
    # maintenance or failover.
    ignore_changes = [zone, high_availability[0].standby_availability_zone]
  }
}

resource "azurerm_postgresql_flexible_server_database" "butterfly" {
  count = local.create_database ? 1 : 0

  name      = var.database_config.database_name
  server_id = azurerm_postgresql_flexible_server.this[0].id
  charset   = var.database_config.charset
  collation = var.database_config.collation
}

# Server parameters. Nothing else is tuned.
resource "azurerm_postgresql_flexible_server_configuration" "max_connections" {
  count = local.create_database ? 1 : 0

  name      = "max_connections"
  server_id = azurerm_postgresql_flexible_server.this[0].id
  value     = tostring(var.database_config.max_connections)
}

resource "azurerm_postgresql_flexible_server_configuration" "idle_in_transaction_session_timeout" {
  count = local.create_database ? 1 : 0

  name      = "idle_in_transaction_session_timeout"
  server_id = azurerm_postgresql_flexible_server.this[0].id
  value     = tostring(var.database_config.idle_in_transaction_session_timeout)
}

resource "azurerm_postgresql_flexible_server_configuration" "azure_extensions" {
  count = local.create_database ? 1 : 0

  name      = "azure.extensions"
  server_id = azurerm_postgresql_flexible_server.this[0].id
  value     = join(",", var.database_config.extensions)
}

resource "azurerm_postgresql_flexible_server_configuration" "require_secure_transport" {
  count = local.create_database ? 1 : 0

  name      = "require_secure_transport"
  server_id = azurerm_postgresql_flexible_server.this[0].id
  value     = "on"
}

# Null with database_config.create = false: the caller sets db-url by hand (keyvault.tf).
locals {
  database_url = local.create_database ? "postgresql://${var.database_config.administrator_login}:${random_password.db[0].result}@${azurerm_postgresql_flexible_server.this[0].fqdn}:5432/${var.database_config.database_name}?sslmode=require" : null
}

# These gained `count` in the bring-your-own-database change; the moves keep
# existing state (and the prevent_destroy server) in place.
moved {
  from = random_password.db
  to   = random_password.db[0]
}

moved {
  from = azurerm_postgresql_flexible_server.this
  to   = azurerm_postgresql_flexible_server.this[0]
}

moved {
  from = azurerm_postgresql_flexible_server_database.butterfly
  to   = azurerm_postgresql_flexible_server_database.butterfly[0]
}

moved {
  from = azurerm_postgresql_flexible_server_configuration.max_connections
  to   = azurerm_postgresql_flexible_server_configuration.max_connections[0]
}

moved {
  from = azurerm_postgresql_flexible_server_configuration.idle_in_transaction_session_timeout
  to   = azurerm_postgresql_flexible_server_configuration.idle_in_transaction_session_timeout[0]
}

moved {
  from = azurerm_postgresql_flexible_server_configuration.azure_extensions
  to   = azurerm_postgresql_flexible_server_configuration.azure_extensions[0]
}

moved {
  from = azurerm_postgresql_flexible_server_configuration.require_secure_transport
  to   = azurerm_postgresql_flexible_server_configuration.require_secure_transport[0]
}

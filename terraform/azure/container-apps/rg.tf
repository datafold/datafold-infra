data "azurerm_client_config" "current" {}

resource "azurerm_resource_group" "this" {
  count = var.resource_group.create ? 1 : 0

  name     = coalesce(var.resource_group.name, "${local.name}-rg")
  location = var.location
  tags     = local.tags
}

data "azurerm_resource_group" "existing" {
  count = var.resource_group.create ? 0 : 1

  name = var.resource_group.name
}

locals {
  # Referencing the resource (not the input) keeps the dependency on it.
  resource_group_name = var.resource_group.create ? azurerm_resource_group.this[0].name : data.azurerm_resource_group.existing[0].name
  resource_group_id   = var.resource_group.create ? azurerm_resource_group.this[0].id : data.azurerm_resource_group.existing[0].id
}

# Suffix for the globally-unique names (Key Vault, Flexible Server FQDN).
resource "random_string" "suffix" {
  length  = 6
  lower   = true
  upper   = false
  numeric = true
  special = false
}

# Two modes (variables.tf → network_config):
#   create = true  — the module builds the VNet, both delegated subnets, the
#                    NAT gateway and the database's private DNS zone + link.
#   create = false — someone else's network: the module creates nothing in it
#                    and changes nothing about it, and takes the subnet and
#                    DNS zone ids it is given. Only the environment (joining
#                    `aca_subnet_id`) and the Flexible Server (joining
#                    `postgres_subnet_id`, registering in the given zone) use it.

locals {
  create_network  = var.network_config.create
  create_database = var.database_config.create

  # Postgres subnet + zone only when the module builds both network and database.
  create_postgres_network = local.create_network && local.create_database

  nat_gateway_enabled = local.create_network && coalesce(var.network_config.nat_gateway_enabled, true)
  internal            = coalesce(var.network_config.internal, !local.create_network)

  # Each CIDR's first and last address as a number, to check at plan time
  # that the `sandboxes` subnet lies in the VNet and beside the other two.
  cidrs = {
    vnet     = var.network_config.vnet_cidr
    aca      = var.network_config.aca_subnet_cidr
    postgres = var.network_config.postgres_subnet_cidr
    sandbox  = var.network_config.sandbox_subnet_cidr
  }
  cidr_first = { for k, c in local.cidrs : k => sum([for i, octet in split(".", cidrhost(c, 0)) : tonumber(octet) * pow(256, 3 - i)]) }
  cidr_last  = { for k, c in local.cidrs : k => local.cidr_first[k] + pow(2, 32 - tonumber(split("/", c)[1])) - 1 }

  aca_subnet_id                = local.create_network ? azurerm_subnet.aca[0].id : var.network_config.aca_subnet_id
  sandbox_subnet_id            = !local.environments_enabled ? null : local.create_network ? azurerm_subnet.sandbox[0].id : var.network_config.sandbox_subnet_id
  postgres_subnet_id           = local.create_postgres_network ? azurerm_subnet.postgres[0].id : var.network_config.postgres_subnet_id
  postgres_private_dns_zone_id = local.create_postgres_network ? azurerm_private_dns_zone.postgres[0].id : var.network_config.postgres_private_dns_zone_id
}

resource "azurerm_virtual_network" "this" {
  count = local.create_network ? 1 : 0

  name                = "${local.name}-vnet"
  location            = var.location
  resource_group_name = local.resource_group_name
  address_space       = [var.network_config.vnet_cidr]
  tags                = local.tags
}

# Container Apps environment infrastructure subnet (workload profiles →
# delegated to Microsoft.App/environments).
resource "azurerm_subnet" "aca" {
  count = local.create_network ? 1 : 0

  name                 = "aca"
  resource_group_name  = local.resource_group_name
  virtual_network_name = azurerm_virtual_network.this[0].name
  address_prefixes     = [var.network_config.aca_subnet_cidr]

  delegation {
    name = "aca"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

# Flexible Server VNet integration subnet.
resource "azurerm_subnet" "postgres" {
  count = local.create_postgres_network ? 1 : 0

  name                 = "postgres"
  resource_group_name  = local.resource_group_name
  virtual_network_name = azurerm_virtual_network.this[0].name
  address_prefixes     = [var.network_config.postgres_subnet_cidr]

  # Flexible Server adds this endpoint to its delegated subnet on creation
  # (backup storage access); declare it so Terraform never strips it.
  service_endpoints = ["Microsoft.Storage"]

  delegation {
    name = "postgres"
    service_delegation {
      name    = "Microsoft.DBforPostgreSQL/flexibleServers"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

# NAT gateway on the ACA subnet: one stable egress IP (outputs.egress_ip) for
# database and warehouse allow-lists, and no dependence on default outbound access.
resource "azurerm_public_ip" "nat" {
  count = local.nat_gateway_enabled ? 1 : 0

  name                = "${local.name}-nat-pip"
  location            = var.location
  resource_group_name = local.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.tags
}

resource "azurerm_nat_gateway" "this" {
  count = local.nat_gateway_enabled ? 1 : 0

  name                    = "${local.name}-nat"
  location                = var.location
  resource_group_name     = local.resource_group_name
  sku_name                = "Standard"
  idle_timeout_in_minutes = 10
  tags                    = local.tags
}

resource "azurerm_nat_gateway_public_ip_association" "this" {
  count = local.nat_gateway_enabled ? 1 : 0

  nat_gateway_id       = azurerm_nat_gateway.this[0].id
  public_ip_address_id = azurerm_public_ip.nat[0].id
}

resource "azurerm_subnet_nat_gateway_association" "aca" {
  count = local.nat_gateway_enabled ? 1 : 0

  subnet_id      = azurerm_subnet.aca[0].id
  nat_gateway_id = azurerm_nat_gateway.this[0].id
}

# Private DNS zone the Flexible Server registers its FQDN in; linked to the
# VNet so the container apps resolve it.
# The environments pool's sandboxes (sandbox.tf): a subnet of their own, with
# the same delegation as the environment's and behind the same NAT gateway,
# so a sandboxed worker leaves from outputs.egress_ip like every other role.
resource "azurerm_subnet" "sandbox" {
  count = local.environments_enabled && local.create_network ? 1 : 0

  name                 = "sandboxes"
  resource_group_name  = local.resource_group_name
  virtual_network_name = azurerm_virtual_network.this[0].name
  address_prefixes     = [var.network_config.sandbox_subnet_cidr]

  delegation {
    name = "sandboxes"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }

  # The default suits the default VNet only; Azure would refuse a subnet
  # outside the VNet or over another one in the middle of an apply.
  lifecycle {
    precondition {
      condition     = local.cidr_first["sandbox"] >= local.cidr_first["vnet"] && local.cidr_last["sandbox"] <= local.cidr_last["vnet"]
      error_message = "network_config.sandbox_subnet_cidr (${var.network_config.sandbox_subnet_cidr}) must lie inside vnet_cidr (${var.network_config.vnet_cidr}). With a VNet range of your own, set sandbox_subnet_cidr to a free range in it."
    }
    precondition {
      condition = alltrue([
        for other in concat(["aca"], local.create_postgres_network ? ["postgres"] : []) :
        local.cidr_last["sandbox"] < local.cidr_first[other] || local.cidr_first["sandbox"] > local.cidr_last[other]
      ])
      error_message = "network_config.sandbox_subnet_cidr (${var.network_config.sandbox_subnet_cidr}) must not overlap aca_subnet_cidr (${var.network_config.aca_subnet_cidr}) or postgres_subnet_cidr (${var.network_config.postgres_subnet_cidr})."
    }
  }
}

resource "azurerm_subnet_nat_gateway_association" "sandbox" {
  count = local.environments_enabled && local.nat_gateway_enabled ? 1 : 0

  subnet_id      = azurerm_subnet.sandbox[0].id
  nat_gateway_id = azurerm_nat_gateway.this[0].id
}

resource "azurerm_private_dns_zone" "postgres" {
  count = local.create_postgres_network ? 1 : 0

  name                = "${local.name}.private.postgres.database.azure.com"
  resource_group_name = local.resource_group_name
  tags                = local.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "postgres" {
  count = local.create_postgres_network ? 1 : 0

  name                  = "${local.name}-vnet"
  resource_group_name   = local.resource_group_name
  private_dns_zone_name = azurerm_private_dns_zone.postgres[0].name
  virtual_network_id    = azurerm_virtual_network.this[0].id
  registration_enabled  = false
  tags                  = local.tags
}

# The resources above gained `count` in the existing-network change; these keep
# existing state in place.
moved {
  from = azurerm_virtual_network.this
  to   = azurerm_virtual_network.this[0]
}

moved {
  from = azurerm_subnet.aca
  to   = azurerm_subnet.aca[0]
}

moved {
  from = azurerm_subnet.postgres
  to   = azurerm_subnet.postgres[0]
}

moved {
  from = azurerm_private_dns_zone.postgres
  to   = azurerm_private_dns_zone.postgres[0]
}

moved {
  from = azurerm_private_dns_zone_virtual_network_link.postgres
  to   = azurerm_private_dns_zone_virtual_network_link.postgres[0]
}

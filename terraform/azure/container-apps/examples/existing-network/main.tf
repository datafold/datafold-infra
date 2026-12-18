terraform {
  required_version = ">= 1.11"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 4.70, < 5.0"
    }
    azapi = {
      source  = "Azure/azapi"
      version = ">= 2.11, < 3.0"
    }
  }
}

# Authenticates with the Azure CLI session (`az login`) or ARM_* variables.
provider "azurerm" {
  subscription_id = var.subscription_id

  # A fresh subscription has none of these registered.
  resource_provider_registrations = "core"
  resource_providers_to_register = [
    "Microsoft.App",
    "Microsoft.DBforPostgreSQL",
    "Microsoft.OperationalInsights",
    "Microsoft.ManagedIdentity",
  ]

  features {
    key_vault {
      purge_soft_delete_on_destroy    = true
      recover_soft_deleted_key_vaults = true
    }
    postgresql_flexible_server {
      restart_server_on_configuration_value_change = true
    }
    resource_group {
      prevent_deletion_if_contains_resources = true
    }
  }
}

# The module requires it; only otel_config.collector uses it.
provider "azapi" {
  subscription_id = var.subscription_id
}

# The network belongs to someone else: the module reads the ids below and
# changes nothing in it. The environment is internal; your load balancer
# forwards to `internal_ingress.backend`.
module "butterfly" {
  source = "../.."

  location = var.location

  registry_config = {
    login_server = var.registry_login_server
    repository   = var.registry_repository
    tag          = var.image_tag
    acr_id       = var.acr_id
  }

  network_config = {
    create                       = false
    aca_subnet_id                = var.aca_subnet_id
    postgres_subnet_id           = var.existing_database ? null : var.postgres_subnet_id
    postgres_private_dns_zone_id = var.existing_database ? null : var.postgres_private_dns_zone_id
  }

  # true: no Flexible Server; set the db-url secret by hand
  # (`terraform output -json commands | jq -r .set_database_url`).
  database_config = {
    create = !var.existing_database
  }

  butterfly_config = {
    hostname        = var.hostname
    create_services = var.create_services
  }

  # An internal environment cannot get a managed certificate.
  custom_domain_config = {
    enabled = var.certificate_id != null
    certificate = {
      source         = "imported"
      certificate_id = var.certificate_id
    }
  }
}

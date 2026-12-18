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

module "butterfly" {
  source = "../.."

  location = var.location

  registry_config = {
    login_server = var.registry_login_server
    repository   = var.registry_repository
    tag          = var.image_tag
    acr_id       = var.acr_id
  }

  butterfly_config = {
    hostname        = var.hostname
    create_services = var.create_services
  }

  custom_domain_config = {
    enabled = var.custom_domain_enabled
  }
}

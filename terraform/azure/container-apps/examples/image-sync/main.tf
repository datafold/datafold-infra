terraform {
  required_version = ">= 1.11"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 4.70, < 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6, < 4.0"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.13, < 1.0"
    }
  }
}

# Authenticates with the Azure CLI session (`az login`) or ARM_* variables.
provider "azurerm" {
  subscription_id = var.subscription_id

  resource_provider_registrations = "core"
  resource_providers_to_register = [
    "Microsoft.App",
    "Microsoft.ContainerRegistry",
    "Microsoft.OperationalInsights",
    "Microsoft.ManagedIdentity",
  ]

  features {
    key_vault {
      purge_soft_delete_on_destroy    = true
      recover_soft_deleted_key_vaults = true
    }
  }
}

# A Container Apps job on a cron trigger, in its own environment, that copies
# the newest Datafold build into a registry and (deploy = true) moves the
# Butterfly deployment onto it. sync.sh is what it runs; README.md has the flow.

data "azurerm_client_config" "current" {}

# Suffix for the globally unique names (registry, Key Vault).
resource "random_string" "suffix" {
  length  = 6
  upper   = false
  special = false
}

locals {
  name = "${var.butterfly_name}-image-sync"

  # The repository in the registry; registry_config.repository of the Butterfly configuration.
  repository = var.butterfly_name
  dest_image = "${azurerm_container_registry.butterfly.login_server}/${local.repository}"

  # The Azure CLI for the job's tools; sync.sh adds crane, checked against this checksum.
  cli_image     = "mcr.microsoft.com/azure-cli:2.91.0"
  crane_version = "v0.22.1"
  crane_sha256  = "0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0"

  butterfly_resource_group = coalesce(var.butterfly_resource_group_name, "${var.butterfly_name}-rg")
}

resource "azurerm_resource_group" "sync" {
  name     = "${local.name}-rg"
  location = var.location
}

# ---- registry ----------------------------------------------------------------

# The job records the build Butterfly runs in the `butterfly-version` tag of
# this resource, and the Butterfly configuration reads it (README). Terraform
# leaves that one tag alone.
resource "azurerm_container_registry" "butterfly" {
  name                = "${replace(var.butterfly_name, "-", "")}${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.sync.name
  location            = var.location
  sku                 = "Standard"
  admin_enabled       = false

  lifecycle {
    ignore_changes = [tags["butterfly-version"]]
  }
}

# ---- Datafold's pull key -----------------------------------------------------

resource "azurerm_key_vault" "sync" {
  name                = "${trimsuffix(substr(var.butterfly_name, 0, 12), "-")}-sync-${random_string.suffix.result}"
  location            = var.location
  resource_group_name = azurerm_resource_group.sync.name
  tenant_id           = data.azurerm_client_config.current.tenant_id
  sku_name            = "standard"

  rbac_authorization_enabled = true
  soft_delete_retention_days = 7
}

resource "azurerm_role_assignment" "kv_secrets_officer_deployer" {
  scope                = azurerm_key_vault.sync.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

# RBAC takes a while to reach the data plane; writing the secret straight
# after the assignment 403s.
resource "time_sleep" "kv_rbac_propagation" {
  create_duration = "120s"
  depends_on      = [azurerm_role_assignment.kv_secrets_officer_deployer]
}

# A `REPLACE_ME` placeholder Terraform never overwrites. Store the key with
# commands.set_source_key; Key Vault references resolve when an execution starts.
resource "azurerm_key_vault_secret" "source_key" {
  name         = "source-key"
  key_vault_id = azurerm_key_vault.sync.id
  value        = "REPLACE_ME"
  content_type = "Datafold's pull key for the Butterfly image — set by hand"

  depends_on = [time_sleep.kv_rbac_propagation]

  lifecycle {
    ignore_changes = [value]
  }
}

# ---- identity ----------------------------------------------------------------

resource "azurerm_user_assigned_identity" "sync" {
  name                = "${local.name}-id"
  location            = var.location
  resource_group_name = azurerm_resource_group.sync.name
}

# Push images, read the registry, and write its `butterfly-version` tag.
resource "azurerm_role_assignment" "sync_registry" {
  for_each = toset(["AcrPush", "Reader", "Tag Contributor"])

  scope                            = azurerm_container_registry.butterfly.id
  role_definition_name             = each.value
  principal_id                     = azurerm_user_assigned_identity.sync.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

resource "azurerm_role_assignment" "sync_source_key" {
  scope                            = azurerm_key_vault_secret.source_key.resource_versionless_id
  role_definition_name             = "Key Vault Secrets User"
  principal_id                     = azurerm_user_assigned_identity.sync.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

# Deploys: start and update the Butterfly jobs and apps, which use the module's
# identity. Only once the deployment exists.
data "azurerm_resource_group" "butterfly" {
  count = var.deploy ? 1 : 0

  name = local.butterfly_resource_group
}

resource "azurerm_role_assignment" "sync_deploy" {
  count = var.deploy ? 1 : 0

  scope                            = data.azurerm_resource_group.butterfly[0].id
  role_definition_name             = "Contributor"
  principal_id                     = azurerm_user_assigned_identity.sync.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

# ---- job ---------------------------------------------------------------------

resource "azurerm_log_analytics_workspace" "sync" {
  name                = "${local.name}-law"
  location            = var.location
  resource_group_name = azurerm_resource_group.sync.name
  sku                 = "PerGB2018"
  retention_in_days   = 30
}

resource "azurerm_container_app_environment" "sync" {
  name                = "${local.name}-env"
  location            = var.location
  resource_group_name = azurerm_resource_group.sync.name
  logs_destination    = "azure-monitor"
}

resource "azurerm_monitor_diagnostic_setting" "sync" {
  name                       = "${local.name}-logs"
  target_resource_id         = azurerm_container_app_environment.sync.id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.sync.id

  enabled_log {
    category = "ContainerAppConsoleLogs"
  }

  enabled_log {
    category = "ContainerAppSystemLogs"
  }
}

# One execution at a time, not retried: the next scheduled one is the retry.
# The timeout covers the migrate job's 30 min plus the rollouts.
resource "azurerm_container_app_job" "sync" {
  name                         = local.name
  location                     = var.location
  resource_group_name          = azurerm_resource_group.sync.name
  container_app_environment_id = azurerm_container_app_environment.sync.id
  replica_timeout_in_seconds   = 3600
  replica_retry_limit          = 0

  schedule_trigger_config {
    cron_expression          = var.schedule
    parallelism              = 1
    replica_completion_count = 1
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.sync.id]
  }

  secret {
    name                = "source-key"
    identity            = azurerm_user_assigned_identity.sync.id
    key_vault_secret_id = azurerm_key_vault_secret.source_key.versionless_id
  }

  template {
    container {
      name    = "sync"
      image   = local.cli_image
      cpu     = 1
      memory  = "2Gi"
      command = ["bash", "-c"]
      args    = [file("${path.module}/sync.sh")]

      dynamic "env" {
        for_each = {
          SOURCE_IMAGE             = var.source_image
          FOLLOW_TAG               = var.follow_tag
          DEST_IMAGE               = local.dest_image
          DEPLOY                   = tostring(var.deploy)
          BUTTERFLY_NAME           = var.butterfly_name
          BUTTERFLY_RESOURCE_GROUP = local.butterfly_resource_group
          CRANE_VERSION            = local.crane_version
          CRANE_SHA256             = local.crane_sha256
          AZURE_CLIENT_ID          = azurerm_user_assigned_identity.sync.client_id
          SUBSCRIPTION_ID          = var.subscription_id
          REGISTRY_ID              = azurerm_container_registry.butterfly.id
        }
        content {
          name  = env.key
          value = env.value
        }
      }

      env {
        name        = "SOURCE_KEY"
        secret_name = "source-key"
      }
    }
  }

  depends_on = [
    azurerm_role_assignment.sync_source_key,
    azurerm_monitor_diagnostic_setting.sync,
  ]
}

# ---- the environments pool: Container Apps Sandboxes ----------------------------
#
# Only with `butterfly_config.environments`. An agent environment runs every
# command in a cell (a bubblewrap sandbox the worker builds), and a cell needs
# unprivileged user namespaces, which a Container Apps app or job refuses
# (measured on the Consumption and a Dedicated profile; no setting allows
# them). A Container Apps Sandbox, a microVM with its own kernel, allows
# them. So the environments pool's worker runs in one:
#
#   an environment's host -> queue `environments` (DATAFOLD_ACTOR_ENVIRONMENT_POOL)
#   the pool controller   -> GET /pools/environments says how many hosts
#   the job below         -> one execution per host: the launcher
#                            (the image entrypoint's `sandbox_burst`)
#   the launcher          -> a sandbox of the same image on the `sandboxes`
#                            subnet, the worker in it; it follows the worker's
#                            output, and deletes the sandbox when it exits
#
# A sandbox is made through the group's data-plane API, by the launcher, never
# by Terraform: only the group and its VNet connection are resources.

# The sandbox's own identity, apart from the deployment's. Code in a sandbox
# can ask the platform for a token of any identity its group carries, so the
# group carries this one alone, and it may do two things: read the secrets the
# worker needs, each by its own role assignment, and pull the image for a
# sandbox's disk. The deployment's identity, which may create and delete
# sandboxes and read the whole vault, is never within a sandbox's reach.
resource "azurerm_user_assigned_identity" "sandbox" {
  count = local.environments_enabled ? 1 : 0

  name                = "${local.name}-sandbox-id"
  location            = var.location
  resource_group_name = local.resource_group_name
  tags                = local.tags
}

resource "azurerm_role_assignment" "sandbox_secret" {
  for_each = local.environments_enabled ? local.sandbox_secrets : {}

  scope                            = "${azurerm_key_vault.this.id}/secrets/${each.value}"
  role_definition_name             = "Key Vault Secrets User"
  principal_id                     = azurerm_user_assigned_identity.sandbox[0].principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

# As for the deployment's identity (identity.tf): only when the caller passes
# the registry's id; otherwise the caller grants AcrPull to
# outputs.environments.sandbox_identity.principal_id.
resource "azurerm_role_assignment" "sandbox_acr_pull" {
  count = local.environments_enabled && var.registry_config.acr_id != null ? 1 : 0

  scope                            = var.registry_config.acr_id
  role_definition_name             = "AcrPull"
  principal_id                     = azurerm_user_assigned_identity.sandbox[0].principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

# One group per deployment, never shared with another: everything in it is
# this deployment's. azurerm has no sandbox group yet, hence azapi; its
# bundled schemas may not know the type either.
resource "azapi_resource" "sandbox_group" {
  count = local.environments_enabled ? 1 : 0

  type      = "Microsoft.App/sandboxGroups@2026-07-01"
  name      = local.sandbox_group
  parent_id = local.resource_group_id
  location  = var.location
  tags      = local.tags

  # The one identity the group lends its sandboxes.
  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.sandbox[0].id]
  }

  body                      = {}
  schema_validation_enabled = false

  depends_on = [azurerm_role_assignment.sandbox_acr_pull, azurerm_role_assignment.sandbox_secret]
}

# Puts a sandbox on the `sandboxes` subnet: it reaches the database at its
# private address and leaves through the subnet's NAT gateway.
resource "azapi_resource" "sandbox_vnet_connection" {
  count = local.environments_enabled ? 1 : 0

  type      = "Microsoft.App/sandboxGroups/vnetConnections@2026-07-01"
  name      = "sandboxes"
  parent_id = azapi_resource.sandbox_group[0].id
  location  = var.location

  body = {
    properties = {
      subnetId = local.sandbox_subnet_id
    }
  }
  schema_validation_enabled = false

  depends_on = [azurerm_subnet_nat_gateway_association.sandbox]
}

# The launcher creates, follows and deletes sandboxes as the deployment's
# identity: the only holder of this role. Whoever holds it can read what a
# sandbox was created with and run commands in it, so no person's account
# gets it here, and a test that grants one removes it.
resource "azurerm_role_assignment" "sandbox_data_owner" {
  count = local.environments_enabled ? 1 : 0

  scope                            = azapi_resource.sandbox_group[0].id
  role_definition_name             = "Container Apps SandboxGroup Data Owner"
  principal_id                     = azurerm_user_assigned_identity.this.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

# One execution per environment host, like a burst job (aca.tf), with three
# differences. Its container is the launcher, so it is small and needs no
# scratch volume: the worker and its files are in the sandbox. Its scale rule
# allows four times `max_hosts`, since the scaler counts a draining host as
# running and a deploy leaves the old build's hosts draining beside the new
# ones; the controller's cap (`environments@max_hosts`) is what bounds the
# pool. And a stopped execution loses nothing: the launcher passes the stop to
# the worker, which drains in the sandbox whether the launcher lives or not.
resource "azurerm_container_app_job" "environments" {
  count = var.butterfly_config.create_services && local.environments_enabled ? 1 : 0

  name                         = local.environments_job_name
  location                     = var.location
  resource_group_name          = local.resource_group_name
  container_app_environment_id = azurerm_container_app_environment.this.id
  workload_profile_name        = "Consumption"

  # A host lives while one of its environments is loaded: a day past the last
  # request, and longer under use.
  replica_timeout_in_seconds = local.burst_replica_timeout_seconds
  replica_retry_limit        = 2

  event_trigger_config {
    parallelism              = 1
    replica_completion_count = 1

    scale {
      min_executions              = 0
      max_executions              = 4 * var.butterfly_config.environments.max_hosts
      polling_interval_in_seconds = 15

      rules {
        name             = "burst-pool"
        custom_rule_type = "metrics-api"
        metadata = {
          url           = local.environments_pool_url
          valueLocation = "jobs"
          targetValue   = "1"
        }
      }
    }
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.this.id]
  }

  dynamic "registry" {
    for_each = var.registry_config.pull_with_identity ? [1] : []
    content {
      server   = var.registry_config.login_server
      identity = azurerm_user_assigned_identity.this.id
    }
  }

  # No secret: the launcher needs none, and the worker reads its own from Key
  # Vault inside the sandbox.

  template {
    container {
      name  = "launcher"
      image = local.image
      # The launcher, by the image entrypoint's command for it, like every
      # other role here (`dbos_worker`, `dbos_controller`).
      args   = ["sandbox_burst"]
      cpu    = 0.25
      memory = "0.5Gi"

      dynamic "env" {
        for_each = local.env_environments
        content {
          name  = env.value.name
          value = env.value.value
        }
      }
    }
  }

  tags = local.tags

  depends_on = [
    azurerm_role_assignment.acr_pull,
    azurerm_role_assignment.sandbox_data_owner,
    azurerm_container_app.controller,
    azurerm_container_app.collector,
  ]
}

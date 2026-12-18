output "registry" {
  description = "The registry, for the Butterfly configuration: it reads the running build from the `butterfly-version` tag of this resource (README)."
  value = {
    name                = azurerm_container_registry.butterfly.name
    resource_group_name = azurerm_resource_group.sync.name
    login_server        = azurerm_container_registry.butterfly.login_server
    repository          = local.repository
    id                  = azurerm_container_registry.butterfly.id
  }
}

output "identity" {
  description = "The identity the job runs as."
  value = {
    principal_id = azurerm_user_assigned_identity.sync.principal_id
    client_id    = azurerm_user_assigned_identity.sync.client_id
  }
}

output "commands" {
  description = "Operator one-liners, each with its `--subscription`: `terraform output -json commands | jq -r .<key> | sh`."
  value = {
    set_source_key = "az keyvault secret set --subscription ${var.subscription_id} --vault-name ${azurerm_key_vault.sync.name} --name ${azurerm_key_vault_secret.source_key.name} --file <key.json from Datafold> --output none"
    run            = "az containerapp job start --subscription ${var.subscription_id} --name ${azurerm_container_app_job.sync.name} --resource-group ${azurerm_resource_group.sync.name} --query name --output tsv"
    executions     = "az containerapp job execution list --subscription ${var.subscription_id} --name ${azurerm_container_app_job.sync.name} --resource-group ${azurerm_resource_group.sync.name} --output table"
    logs           = "az containerapp job logs show --subscription ${var.subscription_id} --name ${azurerm_container_app_job.sync.name} --resource-group ${azurerm_resource_group.sync.name} --container sync --format text"
    version        = "az tag list --subscription ${var.subscription_id} --resource-id ${azurerm_container_registry.butterfly.id} --query 'properties.tags.\"butterfly-version\"' --output tsv"
    images         = "az acr repository show-tags --subscription ${var.subscription_id} --name ${azurerm_container_registry.butterfly.name} --repository ${local.repository} --orderby time_desc --top 5 --output table"
  }
}

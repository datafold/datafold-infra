# One user-assigned identity shared by the environment's apps and job: pulls
# the image from ACR and reads secrets from Key Vault.
resource "azurerm_user_assigned_identity" "this" {
  name                = "${local.name}-id"
  location            = var.location
  resource_group_name = local.resource_group_name
  tags                = local.tags
}

# Only when the caller passes the registry's id; otherwise the caller grants
# AcrPull to outputs.identity.principal_id. Role assignments are addressed by
# scope, so the registry may live in another subscription as long as the
# identity running Terraform may write role assignments there.
resource "azurerm_role_assignment" "acr_pull" {
  count = var.registry_config.acr_id != null ? 1 : 0

  scope                            = var.registry_config.acr_id
  role_definition_name             = "AcrPull"
  principal_id                     = azurerm_user_assigned_identity.this.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

resource "azurerm_role_assignment" "kv_secrets_user" {
  scope                            = azurerm_key_vault.this.id
  role_definition_name             = "Key Vault Secrets User"
  principal_id                     = azurerm_user_assigned_identity.this.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

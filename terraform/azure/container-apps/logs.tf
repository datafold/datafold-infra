resource "azurerm_log_analytics_workspace" "this" {
  name                = "${local.name}-law"
  location            = var.location
  resource_group_name = local.resource_group_name
  sku                 = "PerGB2018"
  retention_in_days   = var.log_config.retention_in_days
  tags                = local.tags
}

# The environment's `azure-monitor` destination (aca.tf): every app's and
# job's stdout lands in ContainerAppConsoleLogs, the platform's events
# (replica starts, image pulls, scaler errors) in ContainerAppSystemLogs.
resource "azurerm_monitor_diagnostic_setting" "environment" {
  name                       = "${local.name}-env-logs"
  target_resource_id         = azurerm_container_app_environment.this.id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.this.id

  enabled_log {
    category = "ContainerAppConsoleLogs"
  }

  enabled_log {
    category = "ContainerAppSystemLogs"
  }
}

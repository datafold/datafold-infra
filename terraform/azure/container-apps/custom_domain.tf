# Bind the public hostname to the server app. Prerequisites
# (outputs.dns_records) must resolve first:
#   TXT   asuid.<hostname>  = custom_domain_verification_id
#   CNAME <hostname>        → server app FQDN
#
# Two certificate paths (custom_domain_config.certificate.source):
#   "managed"  — bind without a certificate first (binding fields ignored),
#                then the platform issues a managed certificate and attaches
#                it (the azurerm documented pattern).
#   "imported" — a certificate uploaded to the environment outside Terraform
#                (outputs.commands.certificate_upload), bound with SNI by its
#                resource id.

locals {
  custom_domain_managed  = var.custom_domain_config.enabled && var.butterfly_config.create_services && var.custom_domain_config.certificate.source == "managed"
  custom_domain_imported = var.custom_domain_config.enabled && var.butterfly_config.create_services && var.custom_domain_config.certificate.source == "imported"
}

resource "azurerm_container_app_custom_domain" "server_managed" {
  count = local.custom_domain_managed ? 1 : 0

  name             = var.butterfly_config.hostname
  container_app_id = azurerm_container_app.server[0].id

  lifecycle {
    ignore_changes = [certificate_binding_type, container_app_environment_certificate_id]
  }
}

resource "azurerm_container_app_environment_managed_certificate" "server" {
  count = local.custom_domain_managed ? 1 : 0

  name                         = "${local.name}-server-cert"
  container_app_environment_id = azurerm_container_app_environment.this.id
  subject_name                 = var.butterfly_config.hostname
  domain_control_validation    = var.custom_domain_config.domain_control_validation
  tags                         = local.tags

  depends_on = [azurerm_container_app_custom_domain.server_managed]
}

resource "azurerm_container_app_custom_domain" "server_imported" {
  count = local.custom_domain_imported ? 1 : 0

  name                                     = var.butterfly_config.hostname
  container_app_id                         = azurerm_container_app.server[0].id
  certificate_binding_type                 = "SniEnabled"
  container_app_environment_certificate_id = var.custom_domain_config.certificate.certificate_id
}

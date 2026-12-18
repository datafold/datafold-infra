variable "subscription_id" {
  description = "Subscription to deploy into."
  type        = string
}

variable "location" {
  description = "Azure region."
  type        = string
  default     = "eastus2"
}

variable "hostname" {
  description = "Public hostname for Butterfly, e.g. butterfly.example.com."
  type        = string
}

variable "registry_login_server" {
  description = "ACR login server holding the Butterfly image, e.g. myregistry.azurecr.io."
  type        = string
}

variable "registry_repository" {
  description = "Repository of the Butterfly image in that registry."
  type        = string
  default     = "datafold/butterfly"
}

variable "image_tag" {
  description = "Butterfly image tag to run."
  type        = string
}

variable "acr_id" {
  description = "Resource id of the ACR; the module grants its identity AcrPull there. Null = grant it yourself."
  type        = string
  default     = null
}

variable "create_services" {
  description = "false for the first apply (infrastructure + migrate job), true once migrate has succeeded."
  type        = bool
  default     = false
}

variable "aca_subnet_id" {
  description = "Existing subnet for the Container Apps environment, delegated to Microsoft.App/environments, /27 or larger."
  type        = string
}

variable "existing_database" {
  description = "true: use an existing PostgreSQL database instead of the module's Flexible Server."
  type        = bool
  default     = false
}

variable "postgres_subnet_id" {
  description = "Existing subnet for the module's Flexible Server, delegated to Microsoft.DBforPostgreSQL/flexibleServers. Unused with existing_database = true."
  type        = string
  default     = null
}

variable "postgres_private_dns_zone_id" {
  description = "Existing private DNS zone `<anything>.postgres.database.azure.com`, linked to the VNet. Unused with existing_database = true."
  type        = string
  default     = null
}

variable "certificate_id" {
  description = "Id of the hostname's certificate uploaded to the environment (`commands.certificate_upload`). Setting it binds the hostname."
  type        = string
  default     = null
}

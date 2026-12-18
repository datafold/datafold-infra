variable "subscription_id" {
  description = "Subscription to deploy into."
  type        = string
}

variable "location" {
  description = "Azure region (must offer availability zones for zone-redundant HA)."
  type        = string
  default     = "eastus2"
}

variable "resource_group_name" {
  description = "Existing resource group to deploy into."
  type        = string
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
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

variable "certificate_id" {
  description = "Resource id of a certificate uploaded to the Container Apps environment. Setting it binds the hostname; null = no custom domain yet."
  type        = string
  default     = null
}

variable "otel_endpoint" {
  description = "OTLP endpoint of your OpenTelemetry Collector, e.g. http://otel-collector.internal:4318. null = the module's collector sends to Azure Monitor."
  type        = string
  default     = null
}

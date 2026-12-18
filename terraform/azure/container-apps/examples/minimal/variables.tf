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

variable "custom_domain_enabled" {
  description = "Bind the hostname once the records in `dns_records` resolve."
  type        = bool
  default     = false
}

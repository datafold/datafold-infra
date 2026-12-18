variable "region" {
  description = "AWS region to deploy into."
  type        = string
}

variable "hostname" {
  description = "Public hostname, e.g. butterfly.example.com."
  type        = string
}

variable "repository_url" {
  description = "Registry path of the Butterfly image without a tag, e.g. 123456789012.dkr.ecr.us-east-1.amazonaws.com/butterfly."
  type        = string
}

variable "image_tag" {
  description = "Image tag to deploy."
  type        = string
}

variable "create_services" {
  description = "false for the first apply; true after the migrate task succeeded."
  type        = bool
  default     = false
}

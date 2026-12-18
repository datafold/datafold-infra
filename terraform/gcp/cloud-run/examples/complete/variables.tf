variable "project_id" {
  description = "GCP project to deploy into."
  type        = string
}

variable "region" {
  description = "Region for Cloud Run, Cloud SQL and the network."
  type        = string
  default     = "us-central1"
}

variable "name" {
  description = "Prefix for every resource name."
  type        = string
  default     = "butterfly"
}

variable "labels" {
  description = "Labels on every resource (module labels + provider default_labels)."
  type        = map(string)
  default = {
    app         = "butterfly"
    environment = "prod"
    managed-by  = "terraform"
  }
}

variable "hostname" {
  description = "Public hostname, e.g. butterfly.example.com."
  type        = string
}

variable "image_repository" {
  description = "Artifact Registry image path without tag."
  type        = string
}

variable "image_tag" {
  description = "Image tag or sha256:<digest>."
  type        = string
}

variable "certificate_name" {
  description = "Name of a global compute ssl-certificate in the project covering var.hostname."
  type        = string
}

variable "create_services" {
  description = "false for the first apply; true after the migrate job succeeded."
  type        = bool
  default     = false
}

variable "otel_endpoint" {
  description = "OTLP endpoint of your OpenTelemetry Collector, e.g. http://otel-collector.internal:4318. null = no export, logs on stdout only."
  type        = string
  default     = null
}

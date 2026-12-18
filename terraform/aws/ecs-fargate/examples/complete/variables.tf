variable "region" {
  description = "AWS region to deploy into."
  type        = string
}

variable "name" {
  description = "Prefix for every resource name."
  type        = string
  default     = "butterfly"
}

variable "tags" {
  description = "Tags for every resource (provider default_tags and the module's own tags)."
  type        = map(string)
  default = {
    Project     = "butterfly"
    Environment = "prod"
    Terraform   = "true"
  }
}

variable "hostname" {
  description = "Public hostname, e.g. butterfly.example.com."
  type        = string
}

variable "repository_url" {
  description = "Registry path of the Butterfly image without a tag."
  type        = string
}

variable "image_tag" {
  description = "Image tag to deploy."
  type        = string
}

variable "certificate_arn" {
  description = "ARN of an ACM certificate for the hostname, in the same region."
  type        = string
}

variable "ingress_cidrs" {
  description = "CIDRs allowed to reach the ALB on :80/:443."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "create_services" {
  description = "false for the first apply; true after the migrate task succeeded."
  type        = bool
  default     = false
}

variable "otel_endpoint" {
  description = "OTLP endpoint of your own OpenTelemetry Collector, e.g. http://otel-collector.internal:4318. null = the module runs its collector, which sends metrics to Amazon Managed Service for Prometheus; logs stay in CloudWatch Logs."
  type        = string
  default     = null
}

variable "region" {
  description = "AWS region to deploy into."
  type        = string
}

variable "vpc_id" {
  description = "The existing VPC (vpc-…)."
  type        = string
}

variable "private_subnet_ids" {
  description = "Subnets for the tasks and RDS, two AZs or more. With single_az (the default) the first one is the zone that runs everything."
  type        = list(string)
}

variable "alb_subnet_ids" {
  description = "Subnets for the internal ALB, two AZs or more."
  type        = list(string)
}

variable "ingress_cidrs" {
  description = "Networks that may reach the ALB on :80 and :443, e.g. your corporate ranges."
  type        = list(string)
}

variable "certificate_arn" {
  description = "ARN of the hostname's certificate, already imported into ACM in this region."
  type        = string
}

variable "rds_kms_key_arn" {
  description = "Customer-managed KMS key ARN for RDS storage; null uses the AWS-managed aws/rds key."
  type        = string
  default     = null
}

variable "hostname" {
  description = "The hostname users open, in your private DNS, e.g. butterfly.corp.example.com."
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

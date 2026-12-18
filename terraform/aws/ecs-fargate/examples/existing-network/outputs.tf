output "dns_records" {
  description = "The hostname record to create in your private DNS (an alias or CNAME to the internal ALB)."
  value       = module.butterfly.dns_records
}

output "alb_dns_name" {
  description = "The internal ALB's DNS name."
  value       = module.butterfly.alb_dns_name
}

output "commands" {
  description = "Operator one-liners (migrate, logs, shell, …)."
  value       = module.butterfly.commands
}

output "public_url" {
  description = "The URL users open."
  value       = module.butterfly.public_url
}

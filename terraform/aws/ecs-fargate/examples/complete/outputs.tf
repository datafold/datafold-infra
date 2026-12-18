output "dns_records" {
  description = "Records to create in your DNS zone."
  value       = module.butterfly.dns_records
}

output "acm_validation" {
  description = "The ACM validation CNAME(s), available after the targeted certificate apply."
  value       = module.butterfly.acm_validation
}

output "commands" {
  description = "Operator one-liners (migrate, logs, shell, …)."
  value       = module.butterfly.commands
}

output "public_url" {
  description = "The URL users open."
  value       = module.butterfly.public_url
}

output "nat_egress_ips" {
  description = "Source IPs to allow-list on your data warehouses."
  value       = module.butterfly.nat_egress_ips
}

output "rds" {
  description = "RDS instance details."
  value       = module.butterfly.rds
}

output "iam_roles" {
  description = "Execution and task role ARNs."
  value       = module.butterfly.iam_roles
}

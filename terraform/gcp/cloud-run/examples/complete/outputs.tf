output "public_url" {
  value = module.butterfly.public_url
}

output "dns_records" {
  description = "Create these in your DNS zone."
  value       = module.butterfly.dns_records
}

output "lb_ip" {
  value = module.butterfly.lb_ip
}

output "nat_egress_ip" {
  description = "Allow-list this on your data warehouse."
  value       = module.butterfly.nat_egress_ip
}

output "service_account" {
  description = "Runtime identity; grant extra roles (e.g. Vertex AI user) here if needed."
  value       = module.butterfly.service_account
}

output "sql" {
  value = module.butterfly.sql
}

output "services" {
  value = module.butterfly.services
}

output "worker_classes" {
  description = "Per worker class: pool name, queues, instances, size."
  value       = module.butterfly.worker_classes
}

output "secret_ids" {
  value = module.butterfly.secret_ids
}

output "commands" {
  value = module.butterfly.commands
}

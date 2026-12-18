output "public_url" {
  value = module.butterfly.public_url
}

output "dns_records" {
  description = "Create these in your DNS zone."
  value       = module.butterfly.dns_records
}

output "nat_egress_ip" {
  description = "Allow-list this on your data warehouse."
  value       = module.butterfly.nat_egress_ip
}

output "commands" {
  value = module.butterfly.commands
}

output "url" {
  description = "The URL users open."
  value       = "https://${var.hostname}"
}

output "database_url" {
  description = "DATAFOLD_DATABASE_URL, also in the namespace's `butterfly` Secret."
  value       = local.database_url
  sensitive   = true
}

output "install_password" {
  description = "DATAFOLD_INSTALL_PASSWORD, asked for by the first-run setup page."
  value       = random_password.install_password.result
  sensitive   = true
}

output "commands" {
  description = "Operator commands for this deployment."
  value = {
    migrate_log = "oc -n ${var.namespace} logs job/${local.fullname}-migrate"
    pods        = "oc -n ${var.namespace} get pods -o custom-columns=NAME:.metadata.name,STATUS:.status.phase,SCC:.metadata.annotations.openshift\\.io/scc"
    server_log  = "oc -n ${var.namespace} logs deploy/${local.fullname}-server -f"
    worker_logs = "oc -n ${var.namespace} logs -l app.kubernetes.io/instance=${var.name},app.kubernetes.io/component=worker-scheduler -f"
  }
}

output "registry_config" {
  description = "The Butterfly module's registry_config: the repository, and `current`, the tag the job moves."
  value = {
    repository_url = local.repository_url
    tag            = "current"
  }
}

output "service_account" {
  description = "The job's service account."
  value       = google_service_account.sync.email
}

output "commands" {
  description = "Operator one-liners: `terraform output -json commands | jq -r .<key> | sh`."
  value = {
    set_source_key = "gcloud secrets versions add ${google_secret_manager_secret.source_key.secret_id} --project ${var.project_id} --data-file=<key.json from Datafold>"
    run            = "gcloud run jobs execute ${google_cloud_run_v2_job.sync.name} --project ${var.project_id} --region ${var.region} --wait"
    logs           = "gcloud logging read 'resource.type=\"cloud_run_job\" AND resource.labels.job_name=\"${google_cloud_run_v2_job.sync.name}\"' --project ${var.project_id} --freshness 1d --order asc --format 'value(timestamp,textPayload)'"
    executions     = "gcloud run jobs executions list --job ${google_cloud_run_v2_job.sync.name} --project ${var.project_id} --region ${var.region}"
    images         = "gcloud artifacts docker images list ${local.repository_url} --include-tags"
  }
}

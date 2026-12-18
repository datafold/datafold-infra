# ---- project / network -------------------------------------------------------

output "project" {
  description = "Project everything was created in."
  value       = local.project
}

output "region" {
  description = "Region of Cloud Run, Cloud SQL, the subnet and Cloud NAT."
  value       = local.region
}

output "network" {
  description = "VPC, subnet and Private Service Access range."
  value = {
    name        = google_compute_network.this.name
    id          = google_compute_network.this.id
    subnet      = google_compute_subnetwork.this.name
    subnet_cidr = google_compute_subnetwork.this.ip_cidr_range
    psa_range   = "${google_compute_global_address.psa.address}/${google_compute_global_address.psa.prefix_length}"
  }
}

output "nat_egress_ip" {
  description = "Cloud NAT static address — the source IP data warehouses, git hosts and LLM APIs see. Null when network_config.nat_static_ip is false (auto-allocated addresses)."
  value       = var.network_config.nat_static_ip ? google_compute_address.nat[0].address : null
}

# ---- database ----------------------------------------------------------------

output "sql" {
  description = "Cloud SQL instance. Private IP only (Private Service Access); sslmode=require."
  value = {
    instance        = google_sql_database_instance.this.name
    connection_name = google_sql_database_instance.this.connection_name
    private_ip      = google_sql_database_instance.this.private_ip_address
    port            = 5432
    database        = var.database_config.database_name
    username        = var.database_config.username
    version         = google_sql_database_instance.this.database_version
    tier            = var.database_config.tier
  }
}

# ---- image -------------------------------------------------------------------

output "image" {
  description = "Image reference every role runs."
  value       = local.image
}

# ---- identity ----------------------------------------------------------------

output "service_account" {
  description = "Runtime service account of every Cloud Run role. Grant it extra roles (e.g. Vertex AI) from the calling configuration."
  value       = google_service_account.run.email
}

# ---- compute -----------------------------------------------------------------

output "jobs" {
  description = "Cloud Run jobs: `migrate` (schema migrations) and `manage` (one-shot manage.py commands). See `commands.migrate` / `commands.manage`."
  value = {
    migrate = google_cloud_run_v2_job.migrate.name
    manage  = google_cloud_run_v2_job.manage.name
  }
}

output "services" {
  description = "Server service (fixed at `server.instances`) and one worker pool (or v2 service) per worker class, keyed by class. Null until butterfly_config.create_services = true."
  value = var.butterfly_config.create_services ? {
    server = {
      name      = google_cloud_run_v2_service.server[0].name
      uri       = google_cloud_run_v2_service.server[0].uri
      ingress   = google_cloud_run_v2_service.server[0].ingress
      revision  = google_cloud_run_v2_service.server[0].latest_ready_revision
      instances = var.butterfly_config.server.instances
    }
    workers = {
      for class, w in local.worker_classes : class => w.mode == "pool" ? {
        name     = google_cloud_run_v2_worker_pool.worker[class].name
        mode     = "pool"
        revision = google_cloud_run_v2_worker_pool.worker[class].latest_ready_revision
        uri      = null
        } : {
        name     = google_cloud_run_v2_service.worker[class].name
        mode     = "service"
        revision = google_cloud_run_v2_service.worker[class].latest_ready_revision
        uri      = google_cloud_run_v2_service.worker[class].uri
      }
    }
  } : null
}

output "worker_classes" {
  description = "Every worker class: its Cloud Run resource name (`<name>-worker-<class>`), mode, queue list (null = every non-explicit queue), size and `instances`, the fixed number of floor workers it runs."
  value = {
    for class, w in local.worker_classes : class => {
      name      = w.name
      mode      = w.mode
      queues    = w.queues
      instances = w.instances
      cpu       = w.cpu
      memory    = w.memory
    }
  }
}

# ---- ingress -----------------------------------------------------------------

output "lb_ip" {
  description = "Static IPv4 of the global load balancer — the value of the A record."
  value       = google_compute_global_address.lb.address
}

output "public_url" {
  description = "Where users reach Butterfly once DNS and the certificate are in place."
  value       = "https://${var.butterfly_config.hostname}"
}

output "certificate" {
  description = "The certificate on the HTTPS proxy. Managed certificates go ACTIVE 15–60 min after the A record resolves; check with commands.cert_status."
  value = {
    source = var.certificate_config.source
    name   = local.certificate_name
  }
}

output "dns_records" {
  description = "Records to create in your DNS zone — this module manages no DNS."
  value = {
    server = {
      name  = var.butterfly_config.hostname
      type  = "A"
      value = google_compute_global_address.lb.address
      ttl   = 300
    }
  }
}

# ---- secrets -----------------------------------------------------------------

output "secret_ids" {
  description = "Secret Manager secret ids by key (db-url, db-password, db-encryption-key, install-password, and the sudo-* / otel-headers placeholders when enabled)."
  value       = local.secret_ids
}

# ---- operator one-liners -----------------------------------------------------

locals {
  gcloud_scope = "--project ${local.project} --region ${local.region}"
  run_v2_base  = "https://run.googleapis.com/v2/projects/${local.project}/locations/${local.region}"
  server_name  = "${local.name}-server"
  log_format   = "--format 'value(timestamp,severity,textPayload,jsonPayload.body)'"
  log_filter = {
    server = "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"${local.server_name}\""
    # Every worker class, whichever shape: `:` is Cloud Logging's substring match.
    worker  = "(resource.type=\"cloud_run_worker_pool\" AND resource.labels.worker_pool_name:\"${local.name}-worker-\") OR (resource.type=\"cloud_run_revision\" AND resource.labels.service_name:\"${local.name}-worker-\")"
    migrate = "resource.type=\"cloud_run_job\" AND resource.labels.job_name=\"${google_cloud_run_v2_job.migrate.name}\""
    manage  = "resource.type=\"cloud_run_job\" AND resource.labels.job_name=\"${google_cloud_run_v2_job.manage.name}\""
  }
  worker_log_filter = {
    for class, w in local.worker_classes : class => w.mode == "pool" ? "resource.type=\"cloud_run_worker_pool\" AND resource.labels.worker_pool_name=\"${w.name}\"" : "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"${w.name}\""
  }
}

output "commands" {
  description = "Ready-to-run operator one-liners: `terraform output -json commands | jq -r .<key> | sh`. The worker pool ones use the Cloud Run v2 REST API so they work with any gcloud version."
  value = merge(
    {
      migrate          = "gcloud run jobs execute ${google_cloud_run_v2_job.migrate.name} ${local.gcloud_scope} --wait"
      manage           = "gcloud run jobs execute ${google_cloud_run_v2_job.manage.name} ${local.gcloud_scope} --wait --args='^|^manage|installation|set-new-deployment-params|--force'"
      migrate_logs     = "gcloud logging read '${local.log_filter.migrate}' --project ${local.project} --freshness 2h --order asc ${local.log_format}"
      manage_logs      = "gcloud logging read '${local.log_filter.manage}' --project ${local.project} --freshness 2h --order asc ${local.log_format}"
      server_logs      = "gcloud logging read '${local.log_filter.server}' --project ${local.project} --freshness 30m --order asc ${local.log_format}"
      worker_logs      = "gcloud logging read '${local.log_filter.worker}' --project ${local.project} --freshness 30m --order asc ${local.log_format}"
      server_proxy     = "gcloud run services proxy ${local.server_name} ${local.gcloud_scope} --port 8080   # needs server.access_mode = \"iam\""
      server_curl      = var.butterfly_config.create_services ? "curl -si -H \"Authorization: Bearer $(gcloud auth print-identity-token)\" ${google_cloud_run_v2_service.server[0].uri}/livez   # needs server.access_mode = \"iam\"" : "(apply with create_services = true first)"
      server_describe  = "gcloud run services describe ${local.server_name} ${local.gcloud_scope}"
      roll_server      = "gcloud run services update ${local.server_name} ${local.gcloud_scope} --update-labels rolled-at=$(date +%Y%m%d-%H%M%S)"
      roll_workers     = join(" && ", [for class in keys(local.worker_classes) : local.worker_roll[class]])
      cert_status      = local.certificate_managed ? "gcloud compute ssl-certificates describe ${local.certificate_name} --global --project ${local.project} --format 'value(managed.status,managed.domainStatus)'" : "gcloud compute ssl-certificates describe ${local.certificate_name} --global --project ${local.project} --format 'value(expireTime)'"
      sql_flags        = "gcloud sql instances describe ${google_sql_database_instance.this.name} --project ${local.project} --format 'value(settings.databaseFlags,settings.ipConfiguration.sslMode,ipAddresses)'"
      install_password = "gcloud secrets versions access latest --secret ${google_secret_manager_secret.install_password.secret_id} --project ${local.project}"
      db_password      = "gcloud secrets versions access latest --secret ${google_secret_manager_secret.db_password.secret_id} --project ${local.project}"
    },
    var.otel_config.headers_secret ? {
      set_otel_headers = "printf '%s' '<key=value,key=value>' | gcloud secrets versions add ${google_secret_manager_secret.otel_headers[0].secret_id} --project ${local.project} --data-file=-"
    } : {},
  )
}

# Per worker class. Worker pools have no gcloud verbs yet, so their commands
# use the Cloud Run v2 REST API. A roll patches only template labels, never
# the instance count.
locals {
  worker_roll = {
    for class, w in local.worker_classes : class => w.mode == "pool" ? "curl -s -X PATCH -H \"Authorization: Bearer $(gcloud auth print-access-token)\" -H 'Content-Type: application/json' '${local.run_v2_base}/workerPools/${w.name}?updateMask=template.labels' -d \"{\\\"template\\\":{\\\"labels\\\":{\\\"rolled-at\\\":\\\"$(date +%Y%m%d-%H%M%S)\\\"}}}\" | jq .metadata.name" : "gcloud run services update ${w.name} ${local.gcloud_scope} --update-labels rolled-at=$(date +%Y%m%d-%H%M%S)"
  }
}

output "worker_commands" {
  description = "Per worker class: `logs` (its Cloud Logging stream), `describe` (for a pool: launch stage, `scaling.manualInstanceCount`, latest ready revision, terminal condition) and `roll` (a new revision; the stopped instances' work is recovered through the executor lease)."
  value = {
    for class, w in local.worker_classes : class => {
      logs     = "gcloud logging read '${local.worker_log_filter[class]}' --project ${local.project} --freshness 30m --order asc ${local.log_format}"
      describe = w.mode == "pool" ? "curl -s -H \"Authorization: Bearer $(gcloud auth print-access-token)\" ${local.run_v2_base}/workerPools/${w.name} | jq '{launchStage, scaling, latestReadyRevision, terminalCondition}'" : "gcloud run services describe ${w.name} ${local.gcloud_scope}"
      roll     = local.worker_roll[class]
    }
  }
}

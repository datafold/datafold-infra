# One image, four roles; role = the container args (argv[1] to the image's
# entrypoint). Env comes from locals.tf so the roles can never drift.
# Every role runs as the same service account with Direct VPC egress
# (ALL_TRAFFIC) through the module's subnet, so Cloud SQL
# is reached on its private IP and the internet through Cloud NAT.

locals {
  vpc_access = {
    network    = google_compute_network.this.id
    subnetwork = google_compute_subnetwork.this.id
  }
}

# Every Cloud Run resource below depends_on the APIs, its secret IAM grants,
# the database and the user: an instance must not start before it can read
# its secrets and open the database.

# ---- jobs ---------------------------------------------------------------------
# Always created (also with create_services=false) so migrate can run before
# the services exist. max_retries = 0: migrate's exit codes (0 ok, 100/101
# retry, 1 fail) must reach the operator (README → "Operations"); Cloud Run
# must not hide them behind its own retries.

resource "google_cloud_run_v2_job" "migrate" {
  project             = local.project
  name                = "${local.name}-migrate"
  location            = local.region
  labels              = var.labels
  deletion_protection = false

  template {
    task_count  = 1
    parallelism = 1

    template {
      service_account       = google_service_account.run.email
      timeout               = var.butterfly_config.migrate.timeout
      max_retries           = 0
      execution_environment = "EXECUTION_ENVIRONMENT_GEN2"

      vpc_access {
        egress = "ALL_TRAFFIC"
        network_interfaces {
          network    = local.vpc_access.network
          subnetwork = local.vpc_access.subnetwork
        }
      }

      containers {
        name  = "migrate"
        image = local.image
        args  = ["migrate"]

        resources {
          limits = {
            cpu    = var.butterfly_config.migrate.cpu
            memory = var.butterfly_config.migrate.memory
          }
        }

        dynamic "env" {
          for_each = local.env_migrate
          content {
            name  = env.key
            value = env.value
          }
        }

        dynamic "env" {
          for_each = local.secret_env
          content {
            name = env.key
            value_source {
              secret_key_ref {
                secret  = env.value
                version = "latest"
              }
            }
          }
        }
      }
    }
  }

  depends_on = [google_project_service.this, google_secret_manager_secret_iam_member.run, google_sql_database.this, google_sql_user.this]
}

# `manage.py` entry point: the image's `manage <args>` role. The default args
# are harmless; every execution overrides them
# (`gcloud run jobs execute --args`, output commands.manage).
resource "google_cloud_run_v2_job" "manage" {
  project             = local.project
  name                = "${local.name}-manage"
  location            = local.region
  labels              = var.labels
  deletion_protection = false

  template {
    task_count  = 1
    parallelism = 1

    template {
      service_account       = google_service_account.run.email
      timeout               = var.butterfly_config.manage.timeout
      max_retries           = 0
      execution_environment = "EXECUTION_ENVIRONMENT_GEN2"

      vpc_access {
        egress = "ALL_TRAFFIC"
        network_interfaces {
          network    = local.vpc_access.network
          subnetwork = local.vpc_access.subnetwork
        }
      }

      containers {
        name  = "manage"
        image = local.image
        args  = ["manage", "--help"]

        resources {
          limits = {
            cpu    = var.butterfly_config.manage.cpu
            memory = var.butterfly_config.manage.memory
          }
        }

        dynamic "env" {
          for_each = local.env_manage
          content {
            name  = env.key
            value = env.value
          }
        }

        dynamic "env" {
          for_each = local.secret_env
          content {
            name = env.key
            value_source {
              secret_key_ref {
                secret  = env.value
                version = "latest"
              }
            }
          }
        }
      }
    }
  }

  depends_on = [google_project_service.this, google_secret_manager_secret_iam_member.run, google_sql_database.this, google_sql_user.this]
}

# ---- server ------------------------------------------------------------------
# v2 service behind the global LB (lb.tf). Port 5000 (Cloud Run injects
# PORT=5000 and the server honours it). Startup probe covers the 40–60 s boot
# (10 s × 18 = 180 s, inside Cloud Run's 240 s cap); /livez and /readyz are
# exempt from the app's HTTPS redirect. Exposure per
# butterfly_config.server.access_mode (locals.tf). A fixed count that
# Terraform owns: min = max = server.instances, no request autoscaling.

resource "google_cloud_run_v2_service" "server" {
  count = var.butterfly_config.create_services ? 1 : 0

  project              = local.project
  name                 = "${local.name}-server"
  location             = local.region
  labels               = var.labels
  ingress              = local.server_ingress
  invoker_iam_disabled = local.server_invoker_iam_disabled
  deletion_protection  = false
  launch_stage         = "GA"

  template {
    service_account                  = google_service_account.run.email
    timeout                          = var.butterfly_config.server.request_timeout
    max_instance_request_concurrency = var.butterfly_config.server.concurrency
    execution_environment            = "EXECUTION_ENVIRONMENT_GEN2"

    scaling {
      min_instance_count = var.butterfly_config.server.instances
      max_instance_count = var.butterfly_config.server.instances
    }

    vpc_access {
      egress = "ALL_TRAFFIC"
      network_interfaces {
        network    = local.vpc_access.network
        subnetwork = local.vpc_access.subnetwork
      }
    }

    containers {
      name  = "server"
      image = local.image
      args  = ["server"]

      ports {
        name           = "http1"
        container_port = 5000
      }

      resources {
        limits = {
          cpu    = var.butterfly_config.server.cpu
          memory = var.butterfly_config.server.memory
        }
        cpu_idle          = !var.butterfly_config.server.cpu_always_allocated
        startup_cpu_boost = true
      }

      startup_probe {
        initial_delay_seconds = 0
        period_seconds        = 10
        timeout_seconds       = 5
        failure_threshold     = 18
        http_get {
          path = "/livez"
          port = 5000
        }
      }

      liveness_probe {
        period_seconds    = 30
        timeout_seconds   = 5
        failure_threshold = 3
        http_get {
          path = "/livez"
          port = 5000
        }
      }

      dynamic "env" {
        for_each = local.env_server
        content {
          name  = env.key
          value = env.value
        }
      }

      dynamic "env" {
        for_each = local.secret_env
        content {
          name = env.key
          value_source {
            secret_key_ref {
              secret  = env.value
              version = "latest"
            }
          }
        }
      }
    }
  }

  traffic {
    type    = "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST"
    percent = 100
  }

  depends_on = [google_project_service.this, google_secret_manager_secret_iam_member.run, google_sql_database.this, google_sql_user.this]
}

# ---- workers -----------------------------------------------------------------
# One worker pool per class (locals.tf → worker_classes), named
# `<name>-worker-<class>`, running exactly `instances` floor workers: a manual
# instance count that Terraform owns and nothing else changes. No executor id
# is pinned: every instance takes a unique one, and when Cloud Run stops an
# instance (a new revision, a crash) its executor lease lapses and the other
# workers recover its PENDING work (~1–2 min). Cloud Run's SIGTERM grace is
# 10 s, so running workflows are not drained. A new revision briefly runs old
# and new instances side by side; the overlap is safe (unique ids, the lease).
#
# Bursts (run-to-completion Cloud Run job executions launched by the pool
# controller) come with a later Butterfly build (README → "Scaling").
#
# Fallback (workers[*].mode = "service"): a v2 service with the liveness port
# as container port, min = max = instances and CPU always allocated.

resource "google_cloud_run_v2_worker_pool" "worker" {
  for_each = var.butterfly_config.create_services ? local.worker_pools : {}

  project             = local.project
  name                = each.value.name
  location            = local.region
  labels              = var.labels
  deletion_protection = false
  launch_stage        = each.value.launch_stage

  scaling {
    scaling_mode          = "MANUAL"
    manual_instance_count = each.value.instances
  }

  template {
    service_account = google_service_account.run.email

    vpc_access {
      egress = "ALL_TRAFFIC"
      network_interfaces {
        network    = local.vpc_access.network
        subnetwork = local.vpc_access.subnetwork
      }
    }

    containers {
      name  = "worker"
      image = local.image
      args  = ["dbos_worker"]

      resources {
        limits = {
          cpu    = each.value.cpu
          memory = each.value.memory
        }
      }

      # Worker HTTP /livez: 200 while crons fire, 503 after 300 s
      # without one; passes while nothing has fired yet. Only floor workers
      # fire crons, and every worker here is one.
      startup_probe {
        initial_delay_seconds = 0
        period_seconds        = 10
        timeout_seconds       = 5
        failure_threshold     = 24
        http_get {
          path = "/livez"
          port = each.value.liveness_port
        }
      }

      liveness_probe {
        period_seconds    = 30
        timeout_seconds   = 10
        failure_threshold = 3
        http_get {
          path = "/livez"
          port = each.value.liveness_port
        }
      }

      dynamic "env" {
        for_each = local.env_worker[each.key]
        content {
          name  = env.key
          value = env.value
        }
      }

      dynamic "env" {
        for_each = local.secret_env
        content {
          name = env.key
          value_source {
            secret_key_ref {
              secret  = env.value
              version = "latest"
            }
          }
        }
      }
    }
  }

  depends_on = [google_project_service.this, google_secret_manager_secret_iam_member.run, google_sql_database.this, google_sql_user.this]
}

resource "google_cloud_run_v2_service" "worker" {
  for_each = var.butterfly_config.create_services ? local.worker_services : {}

  project              = local.project
  name                 = each.value.name
  location             = local.region
  labels               = var.labels
  ingress              = "INGRESS_TRAFFIC_ALL" # IAM-enforced (no invoker binding): only `gcloud run services proxy` reaches /livez
  invoker_iam_disabled = false
  deletion_protection  = false
  launch_stage         = "GA"

  template {
    service_account                  = google_service_account.run.email
    timeout                          = "300s"
    max_instance_request_concurrency = 10
    execution_environment            = "EXECUTION_ENVIRONMENT_GEN2"

    scaling {
      min_instance_count = each.value.instances
      max_instance_count = each.value.instances
    }

    vpc_access {
      egress = "ALL_TRAFFIC"
      network_interfaces {
        network    = local.vpc_access.network
        subnetwork = local.vpc_access.subnetwork
      }
    }

    containers {
      name  = "worker"
      image = local.image
      args  = ["dbos_worker"]

      # Cloud Run injects PORT=<liveness_port>; the worker ignores PORT and
      # binds DATAFOLD_WORKER_LIVENESS_PORT (env_worker) — the same number.
      ports {
        name           = "http1"
        container_port = each.value.liveness_port
      }

      resources {
        limits = {
          cpu    = each.value.cpu
          memory = each.value.memory
        }
        cpu_idle          = false # a worker has no requests; CPU must stay allocated
        startup_cpu_boost = true
      }

      startup_probe {
        initial_delay_seconds = 0
        period_seconds        = 10
        timeout_seconds       = 5
        failure_threshold     = 24
        http_get {
          path = "/livez"
          port = each.value.liveness_port
        }
      }

      liveness_probe {
        period_seconds    = 30
        timeout_seconds   = 10
        failure_threshold = 3
        http_get {
          path = "/livez"
          port = each.value.liveness_port
        }
      }

      dynamic "env" {
        for_each = local.env_worker[each.key]
        content {
          name  = env.key
          value = env.value
        }
      }

      dynamic "env" {
        for_each = local.secret_env
        content {
          name = env.key
          value_source {
            secret_key_ref {
              secret  = env.value
              version = "latest"
            }
          }
        }
      }
    }
  }

  traffic {
    type    = "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST"
    percent = 100
  }

  depends_on = [google_project_service.this, google_secret_manager_secret_iam_member.run, google_sql_database.this, google_sql_user.this]
}

# Releases before worker classes ran one worker at `worker[0]`, named
# `<name>-worker`. It becomes the scheduler class. Its name changes, so it is
# still replaced; the moves keep the plan a replacement instead of an
# unrelated destroy and create.
moved {
  from = google_cloud_run_v2_worker_pool.worker[0]
  to   = google_cloud_run_v2_worker_pool.worker["scheduler"]
}

moved {
  from = google_cloud_run_v2_service.worker[0]
  to   = google_cloud_run_v2_service.worker["scheduler"]
}

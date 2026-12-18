# ---- environment -------------------------------------------------------------

resource "azurerm_container_app_environment" "this" {
  name                = "${local.name}-env"
  location            = var.location
  resource_group_name = local.resource_group_name

  # Console and system logs reach Log Analytics through a diagnostic setting
  # (logs.tf), into the resource-specific tables, not the classic `_CL` ones.
  logs_destination = "azure-monitor"

  infrastructure_subnet_id           = local.aca_subnet_id
  infrastructure_resource_group_name = "${local.name}-env-infra-rg"
  # External: the server is public behind TLS. Internal (network_config.internal):
  # a private static IP in the subnet, reached through the caller's load balancer.
  internal_load_balancer_enabled = local.internal
  zone_redundancy_enabled        = false
  mutual_tls_enabled             = false

  dynamic "workload_profile" {
    for_each = var.workload_profiles
    content {
      name                  = workload_profile.value.name
      workload_profile_type = workload_profile.value.workload_profile_type
      minimum_count         = workload_profile.value.minimum_count
      maximum_count         = workload_profile.value.maximum_count
    }
  }

  tags = local.tags

  depends_on = [azurerm_subnet_nat_gateway_association.aca]
}

# ---- migrate job (one-shot, run before services roll) -----------------------

resource "azurerm_container_app_job" "migrate" {
  name                         = "${local.name}-migrate"
  location                     = var.location
  resource_group_name          = local.resource_group_name
  container_app_environment_id = azurerm_container_app_environment.this.id
  workload_profile_name        = var.butterfly_config.migrate.workload_profile

  replica_timeout_in_seconds = var.butterfly_config.migrate.replica_timeout_in_seconds
  replica_retry_limit        = 0 # exit 100/101 mean "retry by hand", 1 means "fix"

  manual_trigger_config {
    parallelism              = 1
    replica_completion_count = 1
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.this.id]
  }

  dynamic "registry" {
    for_each = var.registry_config.pull_with_identity ? [1] : []
    content {
      server   = var.registry_config.login_server
      identity = azurerm_user_assigned_identity.this.id
    }
  }

  dynamic "secret" {
    for_each = local.secrets
    content {
      name                = secret.key
      identity            = azurerm_user_assigned_identity.this.id
      key_vault_secret_id = secret.value
    }
  }

  template {
    container {
      name   = "migrate"
      image  = local.image
      args   = ["migrate"]
      cpu    = var.butterfly_config.migrate.cpu
      memory = var.butterfly_config.migrate.memory

      dynamic "env" {
        for_each = local.env_migrate
        content {
          name        = env.value.name
          value       = lookup(env.value, "value", null)
          secret_name = lookup(env.value, "secret_name", null)
        }
      }
    }
  }

  tags = local.tags

  # With otel_config.collector, the collector answers before the first export.
  depends_on = [azurerm_role_assignment.acr_pull, azurerm_role_assignment.kv_secrets_user, azurerm_container_app.collector]
}

# ---- server ------------------------------------------------------------------

resource "azurerm_container_app" "server" {
  count = var.butterfly_config.create_services ? 1 : 0

  name                         = "${local.name}-server"
  resource_group_name          = local.resource_group_name
  container_app_environment_id = azurerm_container_app_environment.this.id
  workload_profile_name        = var.butterfly_config.server.workload_profile
  revision_mode                = "Single"
  max_inactive_revisions       = 3

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.this.id]
  }

  dynamic "registry" {
    for_each = var.registry_config.pull_with_identity ? [1] : []
    content {
      server   = var.registry_config.login_server
      identity = azurerm_user_assigned_identity.this.id
    }
  }

  dynamic "secret" {
    for_each = local.secrets
    content {
      name                = secret.key
      identity            = azurerm_user_assigned_identity.this.id
      key_vault_secret_id = secret.value
    }
  }

  # TLS terminates at the ACA ingress (valid cert on *.azurecontainerapps.io
  # and on the managed-certificate custom domain). No plain-HTTP path:
  # allow_insecure_connections=false makes the ingress 301 :80 → :443, and
  # the app's DATAFOLD_ENFORCE_HTTPS is hard-coded true (locals.tf).
  ingress {
    external_enabled           = true
    target_port                = 5000
    transport                  = "http"
    allow_insecure_connections = false

    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }

  template {
    # A fixed count that Terraform owns. With no rule of its own the app gets
    # the platform's default HTTP rule, which min = max leaves nothing to do.
    min_replicas                     = var.butterfly_config.server.instances
    max_replicas                     = var.butterfly_config.server.instances
    termination_grace_period_seconds = 30

    container {
      name   = "server"
      image  = local.image
      args   = ["server"]
      cpu    = var.butterfly_config.server.cpu
      memory = var.butterfly_config.server.memory

      dynamic "env" {
        for_each = local.env_server
        content {
          name        = env.value.name
          value       = lookup(env.value, "value", null)
          secret_name = lookup(env.value, "secret_name", null)
        }
      }

      # Boot to healthy is 40–60 s on 2 vCPU (--preload builds ~390 routes).
      startup_probe {
        transport               = "HTTP"
        path                    = "/livez"
        port                    = 5000
        initial_delay           = 20
        interval_seconds        = 10
        timeout                 = 5
        failure_count_threshold = 10
      }

      liveness_probe {
        transport               = "HTTP"
        path                    = "/livez"
        port                    = 5000
        interval_seconds        = 30
        timeout                 = 5
        failure_count_threshold = 3
      }

      # /readyz does one bounded SELECT 1; a dead worker must not unpublish
      # the web tier, so nothing here looks at the task engine.
      readiness_probe {
        transport               = "HTTP"
        path                    = "/readyz"
        port                    = 5000
        interval_seconds        = 10
        timeout                 = 5
        failure_count_threshold = 3
      }
    }
  }

  tags = local.tags

  # With otel_config.collector, the collector answers before the first export.
  depends_on = [azurerm_role_assignment.acr_pull, azurerm_role_assignment.kv_secrets_user, azurerm_container_app.collector]
}

# ---- floor workers ------------------------------------------------------------
#
# One container app per worker class with floor workers (locals.tf →
# floor_classes), at a fixed `instances` replicas that Terraform owns: no
# ingress, no scale rule. A floor worker fires the scheduled crons and never
# exits on its own. A class with `instances = 0` has no app; its bursts
# (below) serve its queues.

resource "azurerm_container_app" "worker" {
  for_each = var.butterfly_config.create_services ? local.floor_classes : {}

  name                         = each.value.app_name
  resource_group_name          = local.resource_group_name
  container_app_environment_id = azurerm_container_app_environment.this.id
  workload_profile_name        = each.value.workload_profile
  # A new revision starts its replicas beside the old ones, then stops the
  # old: the queues are never unserved, and the overlap is safe (unique
  # executor ids, the Postgres lease).
  revision_mode          = "Single"
  max_inactive_revisions = 3

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.this.id]
  }

  dynamic "registry" {
    for_each = var.registry_config.pull_with_identity ? [1] : []
    content {
      server   = var.registry_config.login_server
      identity = azurerm_user_assigned_identity.this.id
    }
  }

  dynamic "secret" {
    for_each = local.secrets
    content {
      name                = secret.key
      identity            = azurerm_user_assigned_identity.this.id
      key_vault_secret_id = secret.value
    }
  }

  template {
    # A fixed count that Terraform owns. With no rule of its own the app gets
    # the platform's default, which min = max leaves nothing to do.
    min_replicas = each.value.instances
    max_replicas = each.value.instances
    # SIGTERM → up to 90 s drain; running workflows stay PENDING and the
    # executor lease hands them to the other workers.
    termination_grace_period_seconds = each.value.termination_grace_period_seconds

    # Scratch: ephemeral EmptyDir at the paths the image expects (chunked-diff
    # spill, DuckDB, repo checkouts). Size is the replica's ephemeral quota
    # (~12 GiB free observed on a 4 vCPU Consumption replica); per replica,
    # and gone with it.
    volume {
      name         = "data"
      storage_type = "EmptyDir"
    }
    volume {
      name         = "var-lib-datafold"
      storage_type = "EmptyDir"
    }

    container {
      name   = "worker"
      image  = local.image
      args   = ["dbos_worker"]
      cpu    = each.value.cpu
      memory = each.value.memory

      volume_mounts {
        name = "data"
        path = "/data"
      }
      volume_mounts {
        name = "var-lib-datafold"
        path = "/var/lib/datafold"
      }

      dynamic "env" {
        for_each = local.env_floor[each.key]
        content {
          name        = env.value.name
          value       = lookup(env.value, "value", null)
          secret_name = lookup(env.value, "secret_name", null)
        }
      }

      # Worker HTTP /livez: 200 while crons fire, 503 after 300 s
      # without one; passes while nothing has fired yet. Probes work
      # without ingress.
      liveness_probe {
        transport               = "HTTP"
        path                    = "/livez"
        port                    = each.value.liveness_port
        initial_delay           = 30
        interval_seconds        = 30
        timeout                 = 30
        failure_count_threshold = 3
      }
    }
  }

  tags = local.tags

  # With otel_config.collector, the collector answers before the first export.
  depends_on = [azurerm_role_assignment.acr_pull, azurerm_role_assignment.kv_secrets_user, azurerm_container_app.collector]
}

# Releases before worker classes ran one worker app at `worker[0]`, named
# `<name>-worker`. It becomes the scheduler class. Its name changes, so the app
# is still replaced; the move keeps the plan a replacement instead of an
# unrelated destroy and create.
moved {
  from = azurerm_container_app.worker[0]
  to   = azurerm_container_app.worker["scheduler"]
}

# ---- pool controller -----------------------------------------------------------
#
# Only with a burst pool or the environments pool (sandbox.tf). It sizes every burst pool from the queues and the
# live workers in the database, marks surplus bursts `draining` (it never
# stops anything), and answers `GET /pools/<class>` for the burst jobs' scale
# rules. One replica; during a new revision the second waits for the
# controller's database lock and answers the same numbers.

resource "azurerm_container_app" "controller" {
  count = var.butterfly_config.create_services && local.controller_enabled ? 1 : 0

  name                         = local.controller_name
  resource_group_name          = local.resource_group_name
  container_app_environment_id = azurerm_container_app_environment.this.id
  workload_profile_name        = "Consumption"
  revision_mode                = "Single"
  max_inactive_revisions       = 3

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.this.id]
  }

  dynamic "registry" {
    for_each = var.registry_config.pull_with_identity ? [1] : []
    content {
      server   = var.registry_config.login_server
      identity = azurerm_user_assigned_identity.this.id
    }
  }

  dynamic "secret" {
    for_each = local.secrets
    content {
      name                = secret.key
      identity            = azurerm_user_assigned_identity.this.id
      key_vault_secret_id = secret.value
    }
  }

  # Reachable from inside the environment (the jobs' scaler), never from
  # outside it. It answers with pool names and counts, never customer data.
  # TLS only, as everywhere: :80 is redirected and the scaler calls https.
  ingress {
    external_enabled           = false
    target_port                = local.controller_port
    transport                  = "http"
    allow_insecure_connections = false

    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }

  template {
    min_replicas = 1
    max_replicas = 1

    container {
      name   = "controller"
      image  = local.image
      args   = ["dbos_controller"]
      cpu    = local.controller_size.cpu
      memory = local.controller_size.memory

      dynamic "env" {
        for_each = local.env_controller
        content {
          name        = env.value.name
          value       = lookup(env.value, "value", null)
          secret_name = lookup(env.value, "secret_name", null)
        }
      }

      liveness_probe {
        transport               = "HTTP"
        path                    = "/livez"
        port                    = local.controller_port
        interval_seconds        = 30
        timeout                 = 5
        failure_count_threshold = 3
      }

      # Ready only once it listens, so a new revision takes the traffic only
      # then; until it does, the scaler's polls still reach the old replica.
      readiness_probe {
        transport               = "HTTP"
        path                    = "/livez"
        port                    = local.controller_port
        interval_seconds        = 5
        timeout                 = 5
        failure_count_threshold = 3
      }
    }
  }

  tags = local.tags

  # With otel_config.collector, the collector answers before the first export.
  depends_on = [azurerm_role_assignment.acr_pull, azurerm_role_assignment.kv_secrets_user, azurerm_container_app.collector]
}

# ---- burst workers -------------------------------------------------------------
#
# One event-driven job per bursting class (locals.tf → burst_classes). Each
# execution is one burst worker: it serves the class's queues, takes no
# scheduled work, and exits 0 once the controller marks it draining and it has
# finished, or once it has idled past its linger time. Nothing here stops one.
#
# The scale rule reads the controller's `GET /pools/<class>`: `jobs` is the
# bursts the pool needs plus those still draining (the scaler counts a running
# execution whether it drains or not), and `targetValue = 1` makes it the
# number of executions as is. Unknown pool or no tick yet → 503, and the
# scaler starts nothing. No probes: a burst fires no crons, so the worker's
# `/livez` would fail and kill running work.

resource "azurerm_container_app_job" "burst" {
  for_each = var.butterfly_config.create_services ? local.burst_classes : {}

  name                         = each.value.job_name
  location                     = var.location
  resource_group_name          = local.resource_group_name
  container_app_environment_id = azurerm_container_app_environment.this.id
  workload_profile_name        = each.value.workload_profile

  replica_timeout_in_seconds = local.burst_replica_timeout_seconds
  # A burst exits 0 only after a clean drain. Anything else is a failure, and
  # a retry starts a fresh burst; the executor lease recovers the work.
  replica_retry_limit = 2

  event_trigger_config {
    parallelism              = 1
    replica_completion_count = 1

    scale {
      min_executions              = 0
      max_executions              = each.value.burst.max_jobs
      polling_interval_in_seconds = 15

      rules {
        name             = "burst-pool"
        custom_rule_type = "metrics-api"
        metadata = {
          url           = local.burst_pool_url[each.key]
          valueLocation = "jobs"
          targetValue   = "1"
        }
      }
    }
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.this.id]
  }

  dynamic "registry" {
    for_each = var.registry_config.pull_with_identity ? [1] : []
    content {
      server   = var.registry_config.login_server
      identity = azurerm_user_assigned_identity.this.id
    }
  }

  dynamic "secret" {
    for_each = local.secrets
    content {
      name                = secret.key
      identity            = azurerm_user_assigned_identity.this.id
      key_vault_secret_id = secret.value
    }
  }

  template {
    # The same scratch as a floor worker, per execution and gone with it.
    volume {
      name         = "data"
      storage_type = "EmptyDir"
    }
    volume {
      name         = "var-lib-datafold"
      storage_type = "EmptyDir"
    }

    container {
      name   = "worker"
      image  = local.image
      args   = ["dbos_worker"]
      cpu    = each.value.cpu
      memory = each.value.memory

      volume_mounts {
        name = "data"
        path = "/data"
      }
      volume_mounts {
        name = "var-lib-datafold"
        path = "/var/lib/datafold"
      }

      dynamic "env" {
        for_each = local.env_burst[each.key]
        content {
          name        = env.value.name
          value       = lookup(env.value, "value", null)
          secret_name = lookup(env.value, "secret_name", null)
        }
      }
    }
  }

  tags = local.tags

  depends_on = [azurerm_role_assignment.acr_pull, azurerm_role_assignment.kv_secrets_user, azurerm_container_app.controller, azurerm_container_app.collector]
}

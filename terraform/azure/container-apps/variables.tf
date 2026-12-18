# Typed settings: one `*_config` object per concern, with every default
# declared once inside `optional()` so callers only pass overrides.

variable "name" {
  description = "Prefix for every resource name. Lowercase letters, digits and `-`, at most 14 characters (the Key Vault name `<name>-kv-<6 chars>` is capped at 24)."
  type        = string
  default     = "butterfly"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,13}$", var.name))
    error_message = "name must start with a lowercase letter, contain only lowercase letters, digits or `-`, and be 2–14 characters long."
  }
}

variable "location" {
  description = "Azure region for every resource, e.g. `eastus2`."
  type        = string
}

variable "resource_group" {
  description = <<-EOT
    Resource group holding everything except the Container Apps environment's
    platform-managed infrastructure group (`<name>-env-infra-rg`).
    `create = true` (default) creates `name` (default `<name>-rg`) in
    `location`; `create = false` uses an existing group called `name`.
  EOT
  type = object({
    create = optional(bool, true)
    name   = optional(string)
  })
  default = {}

  validation {
    condition     = var.resource_group.create || var.resource_group.name != null
    error_message = "resource_group: create = false needs the `name` of the existing resource group."
  }
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}

variable "network_config" {
  description = <<-EOT
    Where the environment and the database live.

    `create = true` (default): the module builds the VNet. The `aca` subnet is
    delegated to Microsoft.App/environments (workload-profile environments
    need a /27 or larger), the `postgres` subnet to
    Microsoft.DBforPostgreSQL/flexibleServers. The NAT gateway gives the apps
    one static egress IP (outputs.egress_ip) for database/warehouse
    allow-lists.

    `create = false`: a network someone else owns. The module reads nothing
    from it and changes nothing in it (no VNet, subnet, NAT gateway, route
    table, NSG, DNS zone or VNet link). Pass `aca_subnet_id`, a subnet already
    delegated to Microsoft.App/environments; with the module's database
    (database_config.create) also `postgres_subnet_id`, delegated to
    Microsoft.DBforPostgreSQL/flexibleServers, and
    `postgres_private_dns_zone_id`, a zone named
    `<anything>.postgres.database.azure.com` that is already linked to the
    VNet. Egress follows the network's own routing; `nat_gateway_enabled`
    must stay unset.

    `internal` (default: `!create`): the environment gets an internal load
    balancer (a private static IP in the `aca` subnet) and no public
    endpoint. Your own load balancer (Application Gateway, Front Door with
    Private Link, ...) forwards to it over https (outputs.internal_ingress).
    The platform cannot issue managed certificates there:
    custom_domain_config.certificate.source must be "imported".

    Only with `butterfly_config.environments`: the sandboxes of the
    environments pool join a subnet of their own, delegated to
    Microsoft.App/environments and used by nothing else (a Container Apps
    environment cannot share its subnet). `create = true` builds the
    `sandboxes` subnet (`sandbox_subnet_cidr`) behind the same NAT gateway;
    `create = false` needs `sandbox_subnet_id`, in the same VNet as the
    database or one that reaches it.
  EOT
  type = object({
    create = optional(bool, true)

    # create = true
    vnet_cidr            = optional(string, "10.62.0.0/16")
    aca_subnet_cidr      = optional(string, "10.62.0.0/23")
    postgres_subnet_cidr = optional(string, "10.62.2.0/24")
    sandbox_subnet_cidr  = optional(string, "10.62.4.0/23") # only with butterfly_config.environments
    nat_gateway_enabled  = optional(bool)                   # null → create

    # create = false
    aca_subnet_id                = optional(string)
    postgres_subnet_id           = optional(string)
    postgres_private_dns_zone_id = optional(string)
    sandbox_subnet_id            = optional(string) # only with butterfly_config.environments

    internal = optional(bool) # null → !create
  })
  default = {}

  validation {
    condition = alltrue([
      for c in [var.network_config.vnet_cidr, var.network_config.aca_subnet_cidr, var.network_config.postgres_subnet_cidr, var.network_config.sandbox_subnet_cidr] : can(cidrhost(c, 0))
    ])
    error_message = "network_config: vnet_cidr, aca_subnet_cidr, postgres_subnet_cidr and sandbox_subnet_cidr must be valid IPv4 CIDRs."
  }

  validation {
    condition     = tonumber(split("/", var.network_config.aca_subnet_cidr)[1]) <= 27
    error_message = "network_config.aca_subnet_cidr must be a /27 or larger (Container Apps workload-profile environments)."
  }

  validation {
    condition     = var.network_config.create ? var.network_config.aca_subnet_id == null && var.network_config.postgres_subnet_id == null && var.network_config.postgres_private_dns_zone_id == null : var.network_config.aca_subnet_id != null
    error_message = "network_config: create = false needs `aca_subnet_id` (a subnet delegated to Microsoft.App/environments); with create = true the module builds the subnets, so aca_subnet_id, postgres_subnet_id and postgres_private_dns_zone_id must be unset."
  }

  validation {
    condition     = !var.network_config.create || var.network_config.sandbox_subnet_id == null
    error_message = "network_config: with create = true the module builds the `sandboxes` subnet (sandbox_subnet_cidr), so sandbox_subnet_id must be unset."
  }

  validation {
    condition     = var.network_config.create || var.network_config.nat_gateway_enabled != true
    error_message = "network_config: create = false cannot use nat_gateway_enabled; attaching a NAT gateway changes a subnet the module does not own. Egress follows the network's own routing."
  }

  validation {
    condition = alltrue([
      for id in [var.network_config.aca_subnet_id, var.network_config.postgres_subnet_id, var.network_config.sandbox_subnet_id] :
      can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft.Network/virtualNetworks/[^/]+/subnets/[^/]+$", id)) if id != null
    ])
    error_message = "network_config: aca_subnet_id, postgres_subnet_id and sandbox_subnet_id must be Microsoft.Network/virtualNetworks/…/subnets/… resource ids."
  }

  validation {
    condition     = var.network_config.postgres_private_dns_zone_id == null || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft.Network/privateDnsZones/[^/]+\\.postgres\\.database\\.azure\\.com$", var.network_config.postgres_private_dns_zone_id))
    error_message = "network_config.postgres_private_dns_zone_id must be a Microsoft.Network/privateDnsZones resource id whose zone name ends in .postgres.database.azure.com."
  }
}

variable "database_config" {
  description = <<-EOT
    Azure Database for PostgreSQL Flexible Server. VNet-integrated, no public
    access, TLS required, direct connections on 5432. The built-in PgBouncer
    is never enabled: Butterfly's DBOS workflow engine needs session-scoped
    connections, which a transaction-mode pooler breaks. The admin user owns
    the one database; its password is a random_password in state (the app
    needs a static credential, no token auth).

    `high_availability` (null = off) enables zone-redundant or same-zone HA;
    it needs a General Purpose or Memory Optimized SKU (not Burstable `B_*`).

    `create = false`: an existing PostgreSQL database. The module creates no
    server, subnet or DNS zone for it, and every other setting here is
    ignored. Key Vault gets a `db-url` placeholder that you set by hand
    (outputs.commands.set_database_url) before the migrate job runs; the
    password never enters Terraform state. The database must meet what the
    module would otherwise set (README → "Bring your own database").
  EOT
  type = object({
    create                       = optional(bool, true)
    version                      = optional(string, "17")
    sku_name                     = optional(string, "B_Standard_B2ms")
    storage_mb                   = optional(number, 131072)
    auto_grow_enabled            = optional(bool, true)
    backup_retention_days        = optional(number, 7)
    geo_redundant_backup_enabled = optional(bool, false)
    zone                         = optional(string) # null → platform picks; ignored on later plans
    high_availability = optional(object({
      mode                      = optional(string, "ZoneRedundant") # "ZoneRedundant" | "SameZone"
      standby_availability_zone = optional(string)
    }))
    administrator_login = optional(string, "butterfly")
    database_name       = optional(string, "butterfly")
    charset             = optional(string, "UTF8")
    collation           = optional(string, "en_US.utf8")
    # Server parameters. max_connections is static → restart on change.
    max_connections                     = optional(number, 400)
    idle_in_transaction_session_timeout = optional(number, 0)
    # Flexible Server allow-list (`azure.extensions`). The app's own migrations
    # create no extensions, but DBOS's system-schema migration runs
    # `CREATE EXTENSION "uuid-ossp"` — without this entry migrate exits 1.
    extensions = optional(list(string), ["uuid-ossp"])
  })
  default = {}

  validation {
    condition     = tonumber(var.database_config.version) >= 15
    error_message = "database_config.version must be 15 or newer (the app needs PostgreSQL ≥ 15)."
  }

  validation {
    condition     = var.database_config.max_connections >= 400
    error_message = "database_config.max_connections must be at least 400 (each server process opens a pool of ~200 connections, plus the worker's pools)."
  }

  validation {
    condition     = contains(var.database_config.extensions, "uuid-ossp")
    error_message = "database_config.extensions must include \"uuid-ossp\" (DBOS's system-schema migration creates it)."
  }

  validation {
    condition = var.database_config.high_availability == null ? true : (
      contains(["ZoneRedundant", "SameZone"], var.database_config.high_availability.mode) && !startswith(var.database_config.sku_name, "B_")
    )
    error_message = "database_config.high_availability: mode must be ZoneRedundant or SameZone, and HA needs a General Purpose or Memory Optimized sku_name (not Burstable B_*)."
  }

  validation {
    condition     = var.network_config.create || !var.database_config.create || (var.network_config.postgres_subnet_id != null && var.network_config.postgres_private_dns_zone_id != null)
    error_message = "database_config: with network_config.create = false the module's Flexible Server needs network_config.postgres_subnet_id (delegated to Microsoft.DBforPostgreSQL/flexibleServers) and network_config.postgres_private_dns_zone_id (linked to the VNet). Or set database_config.create = false to use an existing database."
  }

  validation {
    condition     = var.database_config.create || (var.network_config.postgres_subnet_id == null && var.network_config.postgres_private_dns_zone_id == null)
    error_message = "database_config: create = false uses an existing database; unset network_config.postgres_subnet_id and postgres_private_dns_zone_id."
  }
}

variable "registry_config" {
  description = <<-EOT
    Where the Butterfly image is pulled from: `<login_server>/<repository>:<tag>`.
    The registry is caller-managed; the module creates none.

    `pull_with_identity = true` (default): the apps pull with the module's
    user-assigned identity, which must hold AcrPull on the registry. Set
    `acr_id` (the registry's resource id, any subscription you can write role
    assignments in) and the module grants it; leave it null and grant AcrPull
    to outputs.identity.principal_id yourself before `create_services = true`.
    `pull_with_identity = false`: anonymous pull from a public registry.
  EOT
  type = object({
    login_server       = string # e.g. myregistry.azurecr.io
    repository         = string # e.g. datafold/butterfly
    tag                = string
    acr_id             = optional(string)
    pull_with_identity = optional(bool, true)
  })

  validation {
    condition     = length(trimspace(var.registry_config.login_server)) > 0 && length(trimspace(var.registry_config.repository)) > 0 && length(trimspace(var.registry_config.tag)) > 0
    error_message = "registry_config: login_server, repository and tag must be non-empty."
  }

  validation {
    condition     = var.registry_config.acr_id == null || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft.ContainerRegistry/registries/[^/]+$", var.registry_config.acr_id))
    error_message = "registry_config.acr_id must be a Microsoft.ContainerRegistry/registries resource id."
  }

  validation {
    condition     = var.registry_config.pull_with_identity || var.registry_config.acr_id == null
    error_message = "registry_config: acr_id only makes sense with pull_with_identity = true."
  }
}

variable "workload_profiles" {
  description = "Workload profiles on the Container Apps environment. `Consumption` must always be present. Add e.g. { name = \"D4\", workload_profile_type = \"D4\", minimum_count = 1, maximum_count = 1 } and point a role's `workload_profile` at it for dedicated capacity."
  type = list(object({
    name                  = string
    workload_profile_type = string
    minimum_count         = optional(number)
    maximum_count         = optional(number)
  }))
  default = [
    { name = "Consumption", workload_profile_type = "Consumption" },
  ]

  validation {
    condition     = contains([for p in var.workload_profiles : p.workload_profile_type], "Consumption")
    error_message = "workload_profiles must include the Consumption profile."
  }
}

variable "butterfly_config" {
  description = <<-EOT
    The application. `hostname` is the public name users reach Butterfly on
    (`DATAFOLD_HOST`); its DNS records are created by the caller
    (outputs.dns_records).

    `create_services = false` on the first apply builds network + database +
    secrets + environment + the migrate job only; run the job, then flip to
    true and apply again.

    Sizing: on the Consumption profile cpu:memory must be 1:2 (0.25/0.5Gi …
    2/4Gi, 4/8Gi); dedicated profiles allow any combination up to the node.

    `forwarded_allow_ips` is the trusted-proxy range for X-Forwarded-*: the
    ACA ingress (Envoy) connects to the container from Azure's
    platform-reserved CIDR (the environment's `platformReservedCidr`,
    100.100.0.0/16 by default), *not* from the infrastructure subnet. With a
    wrong range every non-probe request 307-loops.

    `sudo` (null = off) enables the app's internal admin panel, gated by
    Google OAuth and an e-mail allow-list. The module then creates two Key
    Vault placeholder secrets for the OAuth client that you set by hand.

    Scaling (README → "Scaling"):
    - `server`: a fixed `instances` count that Terraform owns (the app's
      min = max replicas). Every instance may open ~210 database
      connections; size `database_config.max_connections` for it.
    - `workers`: worker *classes* keyed by name (the class is the app's
      `DATAFOLD_WORKER_POOL`). Each class serves its own `queues` with
      `instances` floor workers: one container app `<name>-worker-<class>`
      at a fixed replica count that Terraform owns. The default is three
      classes split by what their work consumes, so a diff that runs out of
      memory stops only a `diffs` worker: `scheduler`, `diffs` and
      `thunderbolt`, one floor worker each at Consumption's largest size.
      Setting `workers` replaces the whole map. With more than one class
      every class must name its queues and the sets must be disjoint;
      together they must cover every queue the app enqueues onto. One class
      with `queues = null` serves everything.
    - The scheduler class: the one class that serves `io` must also serve
      `orchestration`, run at least one floor worker and not burst (only
      floor workers fire the scheduled crons).
    - `burst` (null = off) gives a class a burst pool: an event-driven
      Container Apps job `<name>-burst-<class>` that starts up to `max_jobs`
      run-to-completion burst workers on what the pool controller
      `<name>-controller` (created with the first bursting class) reports.
      A bursting class names its queues, may run zero floor workers, and
      serves neither `io` nor `orchestration`.
    - `environments` (null = off; README → "Environments") is where agent
      environments run. Container Apps cannot build the sandbox ("cell") an
      environment's commands run in, so with it off they are answered
      `no_cell`. With it on, the app places each environment host on the
      `environments` queue, and the job `<name>-burst-environments` starts a
      Container Apps Sandbox (a microVM of the same image) per host, in which
      the worker runs: at most `max_hosts` at once, `cpu` vCPUs each with
      2 GiB of memory and 20 GiB of disk per vCPU (the platform's ratio).
      It needs a Butterfly build whose entrypoint has the `sandbox_burst` command.
  EOT
  type = object({
    hostname            = string
    create_services     = optional(bool, false)
    forwarded_allow_ips = optional(string, "100.100.0.0/16")
    environment         = optional(string, "prod") # DATAFOLD_ENV: dev|test|stag|prod — gates app behaviour (prod: host not editable via API); also the default deployment.environment.name (otel_config)
    log_level           = optional(string, "INFO")
    extra_env_vars      = optional(map(string), {})

    sudo = optional(object({
      allowed_emails = list(string)
    }))

    server = optional(object({
      cpu              = optional(number, 2)
      memory           = optional(string, "4Gi")
      instances        = optional(number, 1) # fixed replica count (min = max), owned by Terraform
      web_workers      = optional(number, 2)
      workload_profile = optional(string, "Consumption")
    }), {})

    # Worker classes. The size fields apply to a class's floor workers and
    # its burst workers; their defaults (4 vCPU / 8 GiB, Consumption's
    # largest) are also the default classes' size.
    workers = optional(map(object({
      queues                           = optional(string)    # DATAFOLD_DBOS_QUEUES: "queue[:slots],…"; null = every non-explicit queue (only with a single class)
      instances                        = optional(number, 1) # floor workers: a fixed replica count that Terraform owns; 0 only with `burst`
      cpu                              = optional(number, 4)
      memory                           = optional(string, "8Gi")
      liveness_port                    = optional(number, 8091)
      workload_profile                 = optional(string, "Consumption")
      termination_grace_period_seconds = optional(number, 120) # floor workers only: Container Apps jobs have no setting for it
      burst = optional(object({
        max_jobs       = number                # most burst workers running at once (the job's max executions)
        linger_seconds = optional(number, 300) # DATAFOLD_WORKER_LINGER_SECONDS: an idle burst worker exits after this (+ up to 20 % jitter)
      }))
      })), {
      # Crons, short work, the parents that mostly wait, and KG builds.
      scheduler = { queues = "io,orchestration,monitors,compute,highmem" }
      # Every diff: 2 + 1 diff slots share 8 GiB (~2 GiB each); a dedicated profile gives more.
      diffs = { queues = "storage,storagehigh,warehouse" }
      # Thunderbolt agent runs (8 at once) and goal runs; a repo clone each.
      thunderbolt = { queues = "thunderbolt,ci" }
    })

    # The environments pool: one sandbox per environment host.
    environments = optional(object({
      max_hosts      = optional(number, 1)   # most environment hosts at once: one per org and build
      cpu            = optional(number, 8)   # vCPUs of a host's sandbox; its memory is 2 GiB and its disk 20 GiB per vCPU (8: 16 GiB, the memory of the app's Kubernetes environments burst)
      linger_seconds = optional(number, 300) # DATAFOLD_WORKER_LINGER_SECONDS: a host's worker that found no work exits after this
    }))

    migrate = optional(object({
      cpu                        = optional(number, 1)
      memory                     = optional(string, "2Gi")
      replica_timeout_in_seconds = optional(number, 1800)
      workload_profile           = optional(string, "Consumption")
    }), {})
  })

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", var.butterfly_config.hostname))
    error_message = "butterfly_config.hostname must be a lowercase DNS name without scheme or path, e.g. butterfly.example.com."
  }

  validation {
    condition     = contains(["dev", "test", "stag", "prod"], var.butterfly_config.environment)
    error_message = "butterfly_config.environment must be one of dev, test, stag, prod (the app raises on anything else)."
  }

  validation {
    condition     = var.butterfly_config.sudo == null ? true : length(var.butterfly_config.sudo.allowed_emails) > 0
    error_message = "butterfly_config.sudo.allowed_emails must list at least one address (set sudo = null to disable the admin panel)."
  }

  validation {
    condition = alltrue([
      for r in concat([var.butterfly_config.server.memory, var.butterfly_config.migrate.memory], [for w in values(var.butterfly_config.workers) : w.memory]) : can(regex("^[0-9.]+Gi$", r))
    ])
    error_message = "butterfly_config.{server,workers[*],migrate}.memory must be of the form <n>Gi (Container Apps units)."
  }

  validation {
    condition     = var.butterfly_config.server.instances >= 1 && floor(var.butterfly_config.server.instances) == var.butterfly_config.server.instances
    error_message = "butterfly_config.server.instances must be a whole number ≥ 1 (the server boots in 40–60 s, so there is no scale-to-zero)."
  }

  validation {
    condition     = length(var.butterfly_config.workers) >= 1 && alltrue([for k in keys(var.butterfly_config.workers) : can(regex("^[a-z][a-z0-9-]{0,14}$", k))])
    error_message = "butterfly_config.workers needs at least one class; class names are lowercase letters, digits and hyphens, 1–15 characters (they become the names `<name>-worker-<class>` and `<name>-burst-<class>` and DATAFOLD_WORKER_POOL)."
  }

  validation {
    condition     = alltrue([for class in keys(var.butterfly_config.workers) : length("${var.name}-worker-${class}") <= 32])
    error_message = "butterfly_config.workers: a class's container app name `<name>-worker-<class>` (and its burst job `<name>-burst-<class>`) must be at most 32 characters (Container Apps limit); shorten `name` or the class name."
  }

  validation {
    condition     = alltrue([for w in values(var.butterfly_config.workers) : w.instances >= 0 && floor(w.instances) == w.instances])
    error_message = "butterfly_config.workers[*].instances must be a whole number ≥ 0: the class's fixed count of floor workers."
  }

  validation {
    condition     = alltrue([for w in values(var.butterfly_config.workers) : w.instances >= 1 || w.burst != null])
    error_message = "butterfly_config.workers[*].instances = 0 needs `burst` on the class: with no floor and no burst pool nothing serves its queues. Set instances ≥ 1, add `burst = { max_jobs = … }`, or remove the class."
  }

  validation {
    condition     = length(var.butterfly_config.workers) == 1 || alltrue([for w in values(var.butterfly_config.workers) : w.queues != null])
    error_message = "butterfly_config.workers: with more than one class every class must set `queues` (null means every non-explicit queue, which would overlap another class)."
  }

  validation {
    condition = alltrue(flatten([
      for w in values(var.butterfly_config.workers) : [
        for e in(w.queues == null ? [] : split(",", w.queues)) : can(regex("^[a-z][a-z-]*(:[1-9][0-9]*)?$", trimspace(e)))
      ]
    ]))
    error_message = "butterfly_config.workers[*].queues is a comma-separated list of `queue` or `queue:slots` (slots ≥ 1), e.g. \"storage:3,storagehigh:2,warehouse\"."
  }

  validation {
    condition = length(distinct(flatten([
      for w in values(var.butterfly_config.workers) : [for e in(w.queues == null ? [] : split(",", w.queues)) : trimspace(split(":", e)[0])]
      ]))) == length(flatten([
      for w in values(var.butterfly_config.workers) : [for e in(w.queues == null ? [] : split(",", w.queues)) : trimspace(split(":", e)[0])]
    ]))
    error_message = "butterfly_config.workers: a queue may be served by one class only (and listed once). The pool controller sizes a burst pool against the floor workers serving its queues, and a queue may belong to one burst pool only."
  }

  # The scheduler class: the one class that serves `io` (a single class with
  # queues = null serves it too). Only floor workers fire the @df_scheduled
  # crons, and parents dispatch their children onto `io`, so that class also
  # serves `orchestration`, always runs a floor worker and never bursts.
  validation {
    condition = length([
      for w in values(var.butterfly_config.workers) : w
      if w.queues == null || contains([for e in(w.queues == null ? [] : split(",", w.queues)) : trimspace(split(":", e)[0])], "io")
    ]) == 1
    error_message = "butterfly_config.workers: exactly one class must serve `io` (name it in that class's `queues`). It is the scheduler class: it also serves `orchestration`, runs at least one floor worker and has no `burst`."
  }

  validation {
    condition = alltrue([
      for w in values(var.butterfly_config.workers) :
      contains([for e in split(",", w.queues) : trimspace(split(":", e)[0])], "orchestration")
      if w.queues != null && contains([for e in(w.queues == null ? [] : split(",", w.queues)) : trimspace(split(":", e)[0])], "io")
    ])
    error_message = "butterfly_config.workers: the class that serves `io` (the scheduler class) must also serve `orchestration`: orchestration parents dispatch their children onto `io`. Add `orchestration` to its `queues`."
  }

  validation {
    condition = alltrue([
      for w in values(var.butterfly_config.workers) : w.instances >= 1 && w.burst == null
      if w.queues == null || contains([for e in(w.queues == null ? [] : split(",", w.queues)) : trimspace(split(":", e)[0])], "io")
    ])
    error_message = "butterfly_config.workers: the scheduler class (the one serving `io`) must run at least one floor worker (instances ≥ 1) and must not set `burst`: only floor workers fire the scheduled crons, and burst workers never take that work."
  }

  # Burst pools (aca.tf → the pool controller and one job per bursting class).
  validation {
    condition     = alltrue([for w in values(var.butterfly_config.workers) : w.queues != null if w.burst != null])
    error_message = "butterfly_config.workers[*].burst needs the class to set `queues`: the pool controller sizes a burst pool from the queues it names (DATAFOLD_BURST_POOLS)."
  }

  validation {
    condition = alltrue([
      for w in values(var.butterfly_config.workers) :
      length(setintersection(toset([for e in split(",", w.queues) : trimspace(split(":", e)[0])]), toset(["io", "orchestration"]))) == 0
      if w.burst != null && w.queues != null
    ])
    error_message = "butterfly_config.workers[*].burst: a bursting class must not serve `io` or `orchestration`; those belong to the scheduler class, which always runs on floor workers."
  }

  validation {
    condition     = alltrue([for w in values(var.butterfly_config.workers) : w.burst.max_jobs >= 1 && floor(w.burst.max_jobs) == w.burst.max_jobs if w.burst != null])
    error_message = "butterfly_config.workers[*].burst.max_jobs must be a whole number ≥ 1: the most burst workers the class runs at once."
  }

  validation {
    condition     = alltrue([for w in values(var.butterfly_config.workers) : w.burst.linger_seconds >= 0 && floor(w.burst.linger_seconds) == w.burst.linger_seconds if w.burst != null])
    error_message = "butterfly_config.workers[*].burst.linger_seconds must be a whole number ≥ 0: how long an idle burst worker waits for work before it exits."
  }

  # The environments pool (sandbox.tf).
  validation {
    condition     = var.butterfly_config.environments == null ? true : var.butterfly_config.environments.max_hosts >= 1 && floor(var.butterfly_config.environments.max_hosts) == var.butterfly_config.environments.max_hosts
    error_message = "butterfly_config.environments.max_hosts must be a whole number ≥ 1: the most environment hosts (one sandbox each) running at once."
  }

  validation {
    condition     = var.butterfly_config.environments == null ? true : contains([0.25, 0.5, 1, 2, 4, 8, 16], var.butterfly_config.environments.cpu)
    error_message = "butterfly_config.environments.cpu must be one of 0.25, 0.5, 1, 2, 4, 8, 16 (a Container Apps Sandbox size); memory is 2 GiB and disk 20 GiB per vCPU."
  }

  validation {
    condition     = var.butterfly_config.environments == null ? true : var.butterfly_config.environments.linger_seconds >= 0 && floor(var.butterfly_config.environments.linger_seconds) == var.butterfly_config.environments.linger_seconds
    error_message = "butterfly_config.environments.linger_seconds must be a whole number ≥ 0."
  }

  validation {
    condition = var.butterfly_config.environments == null ? true : alltrue([
      for class, w in var.butterfly_config.workers :
      class != "environments" && !contains([for e in(w.queues == null ? [] : split(",", w.queues)) : trimspace(split(":", e)[0])], "environments")
    ])
    error_message = "butterfly_config.environments: no worker class may be named `environments` or name the `environments` queue; the pool serves that queue itself, from the job `<name>-burst-environments`."
  }

  validation {
    condition     = var.butterfly_config.environments == null ? true : length("${var.name}-burst-environments") <= 32
    error_message = "butterfly_config.environments: the job name `<name>-burst-environments` must be at most 32 characters (Container Apps limit); `name` may have at most 13."
  }

  validation {
    condition     = var.butterfly_config.environments == null || var.network_config.create || var.network_config.sandbox_subnet_id != null
    error_message = "butterfly_config.environments with network_config.create = false needs network_config.sandbox_subnet_id: a subnet delegated to Microsoft.App/environments, used by nothing else, that reaches the database."
  }
}

variable "custom_domain_config" {
  description = <<-EOT
    Bind `butterfly_config.hostname` to the server app. The platform FQDN
    (`*.azurecontainerapps.io`) has valid TLS from day one and :80 is
    redirected by the ingress, so this is only about the custom hostname.
    Enable after the asuid TXT and the CNAME (outputs.dns_records) resolve;
    binding first fails validation. Certificate, one of two paths:

    - `certificate.source = "managed"` (default): an Azure managed
      certificate issued by the platform for the hostname (free,
      auto-renewed), validated by `domain_control_validation`.
    - `certificate.source = "imported"`: a certificate obtained outside
      Terraform and uploaded to the Container Apps environment
      (`az containerapp env certificate upload`, see outputs.commands),
      passed as `certificate.certificate_id`. The private key never enters
      Terraform state.
  EOT
  type = object({
    enabled                   = optional(bool, false)
    domain_control_validation = optional(string, "CNAME")
    certificate = optional(object({
      source         = optional(string, "managed") # "managed" | "imported"
      certificate_id = optional(string)            # source = "imported" only
    }), {})
  })
  default = {}

  validation {
    condition     = contains(["managed", "imported"], var.custom_domain_config.certificate.source)
    error_message = "custom_domain_config.certificate.source must be \"managed\" (platform-issued for the hostname) or \"imported\" (certificate_id of a certificate uploaded to the environment)."
  }

  validation {
    condition     = var.custom_domain_config.certificate.source == "imported" ? var.custom_domain_config.certificate.certificate_id != null : var.custom_domain_config.certificate.certificate_id == null
    error_message = "custom_domain_config.certificate: source = \"imported\" needs `certificate_id`; source = \"managed\" must not set it."
  }

  validation {
    condition     = var.custom_domain_config.certificate.certificate_id == null || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft.App/managedEnvironments/[^/]+/certificates/[^/]+$", var.custom_domain_config.certificate.certificate_id))
    error_message = "custom_domain_config.certificate.certificate_id must be a Microsoft.App/managedEnvironments/…/certificates/… resource id."
  }

  validation {
    condition     = !var.custom_domain_config.enabled || var.custom_domain_config.certificate.source == "imported" || !coalesce(var.network_config.internal, !var.network_config.create)
    error_message = "custom_domain_config: an internal environment (network_config.internal, the default with network_config.create = false) cannot get a managed certificate; upload one and use certificate.source = \"imported\"."
  }
}

variable "key_vault_config" {
  description = "Key Vault holding the generated secrets. RBAC mode; the identity running Terraform gets Secrets Officer so it can write values."
  type = object({
    soft_delete_retention_days = optional(number, 7)
    purge_protection_enabled   = optional(bool, false)
  })
  default = {}
}

variable "log_config" {
  description = "Log Analytics workspace that receives Container Apps console/system logs."
  type = object({
    retention_in_days = optional(number, 30)
  })
  default = {}
}

variable "otel_config" {
  description = <<-EOT
    Logs and OpenTelemetry. Butterfly always writes its logs to stdout as one
    JSON object per line, shaped like an OTel log record; the environment's
    diagnostic setting carries them to Log Analytics (ContainerAppConsoleLogs)
    with no setting here. OTLP export of logs, metrics and traces happens only
    when there is somewhere to send it, and is configured entirely by the
    standard OTEL_* variables (no vendor agent, no Datafold-specific flags).
    Two ways, mutually exclusive:

    - `collector`: the module runs an OpenTelemetry Collector (one container
      app, `<name>-otel`, internal ingress) and points every role at it. The
      collector sends to Azure Monitor's own OTLP ingestion with the module's
      managed identity, no secret: logs to OTelLogs and traces to OTelSpans in
      the module's Log Analytics workspace, metrics to an Azure Monitor
      workspace (managed Prometheus) the module creates. `image` is the
      otelcol-contrib image (≥ 0.148); from the module's registry it is pulled
      with the identity. `metrics_readers`: principals (users, groups,
      service principals) that get `Monitoring Data Reader` on the Azure
      Monitor workspace, so they can run PromQL; Reader or Owner on the
      subscription does not include it. Keyed by a name you choose, so adding
      or removing one never touches the others. The identity running
      Terraform always gets the role.
    - `endpoint`: OTEL_EXPORTER_OTLP_ENDPOINT, a collector or backend you run
      (http/protobuf, port 4318, unless `env` says otherwise).

    Neither = nothing is exported; logs stay in Log Analytics only.

    - `headers_secret`: creates a secret `otel-headers (Key Vault)` injected as
      OTEL_EXPORTER_OTLP_HEADERS (`key=value,key=value`, e.g. a vendor
      ingestion key). It starts as a `REPLACE_ME` placeholder Terraform never
      overwrites: set the real value by hand (outputs.commands), then roll the
      services. Only needed when `endpoint` wants credentials.
    - `resource_attributes`: merged over the module's defaults
      `deployment.environment.name` = butterfly_config.environment and
      `datafold.deployment` = var.name. The app emits only process facts and
      leaves the deployment's attributes to a collector; the module sets them
      through OTEL_RESOURCE_ATTRIBUTES so they are there with either way out.
      They also appear in the `resource` field of every stdout line.
    - `env`: any other OTEL_* variable, e.g. `OTEL_LOGS_EXPORTER = "otlp"`
      (stop the stdout copy once the collector receives the logs),
      `OTEL_EXPORTER_OTLP_PROTOCOL = "grpc"` (`endpoint` only; the module's
      collector takes http/protobuf), `OTEL_TRACES_SAMPLER`,
      `OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE = "DELTA"` (Datadog).
  EOT
  type = object({
    endpoint            = optional(string)
    headers_secret      = optional(bool, false)
    resource_attributes = optional(map(string), {})
    env                 = optional(map(string), {})
    collector = optional(object({
      image  = optional(string, "otel/opentelemetry-collector-contrib:0.161.0")
      cpu    = optional(number, 0.5)
      memory = optional(string, "1Gi")
      metrics_readers = optional(map(object({
        principal_id   = string
        principal_type = string # User | Group | ServicePrincipal
      })), {})
    }))
  })
  default = {}

  validation {
    condition     = var.otel_config.endpoint == null || var.otel_config.collector == null
    error_message = "otel_config: set `endpoint` (your own collector) or `collector` (the module runs one that sends to Azure Monitor), not both."
  }

  validation {
    condition     = var.otel_config.collector == null || can(regex("^[0-9.]+Gi$", var.otel_config.collector.memory))
    error_message = "otel_config.collector.memory must be of the form <n>Gi (Container Apps units)."
  }

  # Null-guarded with a ternary, not `||`: Terraform 1.11 evaluates both sides.
  validation {
    condition = alltrue([
      for k, r in(var.otel_config.collector == null ? {} : var.otel_config.collector.metrics_readers) :
      contains(["User", "Group", "ServicePrincipal"], r.principal_type) && can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", r.principal_id))
    ])
    error_message = "otel_config.collector.metrics_readers: each entry needs `principal_id` (the Entra object id, a GUID) and `principal_type` (User, Group or ServicePrincipal)."
  }

  # Azure allows one assignment per principal, role and scope: a principal
  # named twice would fail the apply with RoleAssignmentExists.
  validation {
    condition = (var.otel_config.collector == null ? true :
      length(distinct([for r in values(var.otel_config.collector.metrics_readers) : lower(r.principal_id)])) == length(var.otel_config.collector.metrics_readers)
    )
    error_message = "otel_config.collector.metrics_readers: each principal_id may appear only once."
  }

  validation {
    condition     = var.otel_config.endpoint == null || can(regex("^https?://[^\\s]+$", var.otel_config.endpoint))
    error_message = "otel_config.endpoint must be an http:// or https:// URL (e.g. http://otel-collector.internal:4318)."
  }

  validation {
    condition = alltrue([
      for k in keys(var.otel_config.env) :
      startswith(k, "OTEL_") && !contains(["OTEL_EXPORTER_OTLP_ENDPOINT", "OTEL_EXPORTER_OTLP_HEADERS", "OTEL_RESOURCE_ATTRIBUTES"], k)
    ])
    error_message = "otel_config.env takes OTEL_* variables only; use otel_config.endpoint, headers_secret and resource_attributes for OTEL_EXPORTER_OTLP_ENDPOINT, OTEL_EXPORTER_OTLP_HEADERS and OTEL_RESOURCE_ATTRIBUTES."
  }

  validation {
    condition = alltrue([
      for k, v in var.otel_config.resource_attributes :
      can(regex("^[A-Za-z0-9._-]+$", k)) && can(regex("^[^,=\\s]+$", v))
    ])
    error_message = "otel_config.resource_attributes: keys are letters, digits, `.`, `_`, `-`; values must not contain `,`, `=` or whitespace (OTEL_RESOURCE_ATTRIBUTES is a `k=v,k=v` list)."
  }
}

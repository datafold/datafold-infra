# Typed settings: one `*_config` object per concern, with every default
# declared once inside `optional()` so callers only pass overrides. The AWS
# and Azure modules in this repository expose the same surface where the
# platforms allow it.

variable "project_id" {
  description = "GCP project to deploy into. Every resource is created in this project; the caller's google provider only needs credentials."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "project_id must be a GCP project id (6–30 lowercase letters, digits or hyphens, starting with a letter)."
  }
}

variable "region" {
  description = "Region for Cloud Run, Cloud SQL, the subnet and Cloud NAT."
  type        = string
  default     = "us-central1"
}

variable "name" {
  description = "Prefix for every resource name (network, Cloud SQL instance, secrets, service account, Cloud Run services/jobs, load balancer components). Short, because the service account id is `<name>-run` (max 30 characters)."
  type        = string
  default     = "butterfly"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,18}[a-z0-9]$", var.name))
    error_message = "name must be 2–20 lowercase letters, digits or hyphens, start with a letter and not end with a hyphen."
  }
}

variable "enable_apis" {
  description = "Enable the Google APIs this module needs (run, sqladmin, compute, servicenetworking, secretmanager, artifactregistry, iam, logging). They are never disabled on destroy. Set false when the project's APIs are managed elsewhere."
  type        = bool
  default     = true
}

variable "labels" {
  description = "Labels applied to the resources that support them (Cloud Run, Cloud SQL, secrets, addresses, forwarding rules). Set `default_labels` on your google provider as well to cover everything else. GCP labels are lowercase."
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for k, v in var.labels : can(regex("^[a-z][a-z0-9_-]{0,62}$", k)) && can(regex("^[a-z0-9_-]{0,63}$", v))])
    error_message = "labels: keys and values must be lowercase letters, digits, `_` or `-` (GCP label rules)."
  }
}

variable "network_config" {
  description = <<-EOT
    A new custom-mode VPC with one subnet (Private Google Access on) for
    Cloud Run Direct VPC egress, a Private Service Access range for Cloud SQL,
    and a Cloud Router + Cloud NAT. With `nat_static_ip` the NAT uses one
    reserved address — the source IP your data warehouses, git hosts and LLM
    APIs see, so it can be allow-listed. Pick CIDRs that do not overlap
    anything you peer or VPN with.
  EOT
  type = object({
    subnet_cidr    = optional(string, "10.61.0.0/20")
    psa_cidr       = optional(string, "10.61.16.0/20") # Private Service Access (Cloud SQL private IP) allocation
    nat_static_ip  = optional(bool, true)
    nat_log_filter = optional(string, "ERRORS_ONLY") # ALL | ERRORS_ONLY | TRANSLATIONS_ONLY
  })
  default = {}

  validation {
    condition     = can(cidrhost(var.network_config.subnet_cidr, 0)) && can(cidrhost(var.network_config.psa_cidr, 0))
    error_message = "network_config: subnet_cidr and psa_cidr must be valid IPv4 CIDRs."
  }

  validation {
    condition     = tonumber(split("/", var.network_config.psa_cidr)[1]) >= 16 && tonumber(split("/", var.network_config.psa_cidr)[1]) <= 24
    error_message = "network_config.psa_cidr must be /16–/24 (Cloud SQL needs at least a /24 allocated to Private Service Access)."
  }

  validation {
    condition     = contains(["ALL", "ERRORS_ONLY", "TRANSLATIONS_ONLY"], var.network_config.nat_log_filter)
    error_message = "network_config.nat_log_filter must be ALL, ERRORS_ONLY or TRANSLATIONS_ONLY."
  }
}

variable "database_config" {
  description = <<-EOT
    Cloud SQL for PostgreSQL. Private IP only (Private Service Access), TLS
    required (`ssl_mode`), direct connections on 5432 — no managed connection
    pooling and no Auth Proxy sidecar: Butterfly's DBOS workflow engine needs
    session-scoped connections (advisory locks, LISTEN/NOTIFY), which a
    transaction-mode pooler breaks. One user owns the one database; its
    password is a random_password kept in state (the app needs a static
    credential, it cannot use IAM database auth).

    `name_suffix` appends a random hex to the instance name because Cloud SQL
    blocks a deleted instance's name for about a week — without it a
    teardown/recreate cycle fails on the name. `availability_type =
    "REGIONAL"` gives a high-availability standby in a second zone.
  EOT
  type = object({
    database_version      = optional(string, "POSTGRES_17")
    tier                  = optional(string, "db-custom-2-7680") # 2 vCPU / 7.5 GiB
    edition               = optional(string, "ENTERPRISE")
    availability_type     = optional(string, "ZONAL") # ZONAL | REGIONAL
    disk_type             = optional(string, "PD_SSD")
    disk_size             = optional(number, 50)
    disk_autoresize_limit = optional(number, 200)

    backup_start_time              = optional(string, "04:00") # UTC
    retained_backups               = optional(number, 7)
    point_in_time_recovery         = optional(bool, true)
    transaction_log_retention_days = optional(number, 7)
    maintenance_day                = optional(number, 7) # 1 = Monday … 7 = Sunday
    maintenance_hour               = optional(number, 6) # UTC
    deletion_protection            = optional(bool, true)
    name_suffix                    = optional(bool, true)

    username      = optional(string, "butterfly")
    database_name = optional(string, "butterfly")

    # Each server instance opens up to ~210 connections and every worker
    # instance its own pool, so 400 is the floor; raise it with
    # server.instances and the workers' instances. Pinned explicitly so a
    # tier change cannot silently lower Cloud SQL's tier-derived default.
    max_connections                     = optional(number, 400)
    idle_in_transaction_session_timeout = optional(number, 0)

    ssl_mode       = optional(string, "ENCRYPTED_ONLY")
    query_insights = optional(bool, false)
  })
  default = {}

  validation {
    condition     = can(regex("^POSTGRES_(1[5-9]|[2-9][0-9])$", var.database_config.database_version))
    error_message = "database_config.database_version must be POSTGRES_15 or newer (Butterfly needs PostgreSQL ≥ 15; 17 is recommended)."
  }

  validation {
    condition     = contains(["ZONAL", "REGIONAL"], var.database_config.availability_type)
    error_message = "database_config.availability_type must be ZONAL or REGIONAL."
  }

  validation {
    condition     = var.database_config.max_connections >= 400
    error_message = "database_config.max_connections must be at least 400 (each server instance opens up to ~210 connections, plus the worker)."
  }

  validation {
    condition     = var.database_config.ssl_mode == "ENCRYPTED_ONLY"
    error_message = "database_config.ssl_mode must be ENCRYPTED_ONLY: TLS is mandatory and the app cannot present client certificates (TRUSTED_CLIENT_CERTIFICATE_REQUIRED)."
  }

  validation {
    condition     = var.database_config.maintenance_day >= 1 && var.database_config.maintenance_day <= 7 && var.database_config.maintenance_hour >= 0 && var.database_config.maintenance_hour <= 23
    error_message = "database_config.maintenance_day must be 1–7 and maintenance_hour 0–23."
  }
}

variable "registry_config" {
  description = <<-EOT
    Where Cloud Run pulls the Butterfly image from. This module creates no
    repository and grants no registry IAM: put the image in an Artifact
    Registry Docker repository you own (README → "Image").

    - Same project as `project_id`: nothing else to do — the Cloud Run
      service agent reads same-project repositories by default.
    - Another project: grant `roles/artifactregistry.reader` on that
      repository to `service-<PROJECT_NUMBER>@serverless-robot-prod.iam.gserviceaccount.com`
      (the Cloud Run service agent of `project_id`).

    `tag` is an image tag, or a digest in the form `sha256:<hex>` (pinned by
    digest, recommended for production).
  EOT
  type = object({
    repository_url = string # e.g. us-central1-docker.pkg.dev/my-project/butterfly/butterfly (no tag)
    tag            = string
  })

  validation {
    condition     = can(regex("^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)+$", var.registry_config.repository_url))
    error_message = "registry_config.repository_url must be an image path without tag or digest, e.g. us-central1-docker.pkg.dev/my-project/butterfly/butterfly."
  }

  validation {
    condition     = can(regex("^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$", var.registry_config.tag)) || can(regex("^sha256:[0-9a-f]{64}$", var.registry_config.tag))
    error_message = "registry_config.tag must be a Docker tag ([A-Za-z0-9_][A-Za-z0-9_.-]{0,127}) or a digest sha256:<64 hex>."
  }
}

variable "butterfly_config" {
  description = <<-EOT
    The application. `hostname` is required: the public name users reach
    Butterfly on (`DATAFOLD_HOST`, the managed certificate's domain).

    `create_services = false` (the default) builds network + Cloud SQL +
    secrets + service account + jobs + load balancer only. Execute the
    migrate job, then set it to true and apply again for server + workers
    (README → "Deployment flow").

    Sizing is in Cloud Run units (`cpu` "1"|"2"|"4"|"6"|"8", `memory`
    "<n>Gi"|"<n>Mi"); the validation below encodes Cloud Run's memory →
    minimum CPU grid (> 4 GiB needs 2 vCPU, > 8 GiB needs 4, > 16 GiB needs 6,
    > 24 GiB needs 8, max 32 GiB) so the plan fails before the API does.

    `forwarded_allow_ips` is the trusted-proxy range for X-Forwarded-*.
    Cloud Run fronts every request through its own proxy, which the container
    sees as a link-local TCP peer; `169.254.0.0/16` is verified to work. A
    wrong value makes every request 307-redirect to itself. There is no
    plain-HTTP path: `DATAFOLD_ENFORCE_HTTPS` is always true and the load
    balancer's :80 only redirects.

    `server.access_mode`: `"lb"` (default) = ingress internal + load
    balancer, invoker IAM check disabled so the serverless NEG can reach the
    service (no `allUsers` binding is created); `"iam"` = ingress all with the
    invoker IAM check enforced — a pre-DNS smoke-test mode reachable only
    through `gcloud run services proxy` (IAM-authenticated TLS to *.run.app);
    the load balancer answers 403 in this mode.

    Scaling (README → "Scaling"). Every count is fixed and Terraform owns
    it; nothing on Cloud Run scales on load:
    - `server.instances`: the server's instance count (min = max). Every
      instance may open ~210 database connections; size
      `database_config.max_connections` for it.
    - `workers`: worker *classes* keyed by name, one worker pool
      `<name>-worker-<class>` each, running `instances` floor workers
      (`DATAFOLD_WORKER_ROLE = floor`, `DATAFOLD_WORKER_POOL = <class>`, no
      pinned executor id) that serve the class's `queues`. The default is
      three classes split by what their work consumes, so a diff that runs
      out of memory stops only a `diffs` worker: `scheduler`, `diffs` and
      `thunderbolt`. Setting `workers` replaces the whole map. One class
      with `queues = null` serves every queue a stock worker can. With
      more than one class every class must name its queues, the lists must
      be disjoint and together cover every queue the app enqueues onto.
      Exactly one class, the scheduler class, serves `io`: the single
      `queues = null` class, or the class that names `io`, which must also
      name `orchestration`. Burst workers (Cloud Run
      job executions launched by the pool controller) arrive with a later
      Butterfly build; there is no `burst` setting here yet.

    `mode` (per class): `"pool"` (default) = Cloud Run worker pool (no port,
    no URL, manual instance count); `"service"` = fallback v2 service with
    container port = liveness port, min = max = instances, CPU always
    allocated, ingress all + invoker IAM enforced so `gcloud run services
    proxy` can reach /livez.

    `sudo`: Datafold's internal support panel ("sudo mode", Google OAuth).
    Leave null (the default) unless Datafold support asks you to enable it;
    when set, two Secret Manager placeholders are created for the OAuth
    client id/secret (README → "Secrets").
  EOT
  type = object({
    hostname            = string
    create_services     = optional(bool, false)
    forwarded_allow_ips = optional(string, "169.254.0.0/16")
    environment         = optional(string, "prod") # DATAFOLD_ENV: dev|test|stag|prod — gates app behaviour (prod: host not editable via API); also the default deployment.environment.name (otel_config)
    log_level           = optional(string, "INFO")
    extra_env_vars      = optional(map(string), {})

    sudo = optional(object({
      allowed_emails = list(string)
    }))

    server = optional(object({
      cpu                  = optional(string, "2")
      memory               = optional(string, "8Gi")
      instances            = optional(number, 1) # fixed: Cloud Run min = max = instances
      concurrency          = optional(number, 80)
      request_timeout      = optional(string, "300s")
      web_workers          = optional(number, 4)
      cpu_always_allocated = optional(bool, true)   # false = CPU throttled outside requests (cheaper; background threads starve)
      access_mode          = optional(string, "lb") # "lb" | "iam"
    }), {})

    # Worker classes, each a fixed count of floor workers. The attribute
    # defaults below apply to a class you define; the default map sizes each
    # class for its work.
    workers = optional(map(object({
      queues        = optional(string)         # DATAFOLD_DBOS_QUEUES: "queue[:slots],…"; null = every non-explicit queue (only with a single class)
      instances     = optional(number, 1)      # floor workers of this class: fixed, Terraform-owned
      mode          = optional(string, "pool") # "pool" | "service"
      launch_stage  = optional(string, "GA")   # pool only; "BETA" if the API refuses GA for worker pools
      cpu           = optional(string, "4")    # Cloud Run: > 8 GiB needs ≥ 4 vCPU
      memory        = optional(string, "16Gi")
      liveness_port = optional(number, 8091)
      # Scratch: the whole Cloud Run filesystem is a writable in-memory
      # overlay, so the image's /data/* and /var/lib/datafold/* work as-is and
      # count against instance memory. Path overrides go here if needed.
      scratch_env = optional(map(string), {})
      })), {
      # Crons, short work, the parents that mostly wait, and KG builds.
      scheduler = { queues = "io,orchestration,monitors,compute,highmem", cpu = "2", memory = "8Gi" }
      # Every diff: 2 + 1 diff slots share 32 GiB (~8.4 GiB each). Scratch is memory here.
      diffs = { queues = "storage,storagehigh,warehouse", cpu = "8", memory = "32Gi" }
      # Thunderbolt agent runs (8 at once) and goal runs; a repo clone each, in memory.
      thunderbolt = { queues = "thunderbolt,ci", cpu = "4", memory = "16Gi" }
    })

    migrate = optional(object({
      cpu     = optional(string, "1")
      memory  = optional(string, "2Gi")
      timeout = optional(string, "1800s") # per attempt; migrate's own lock wait is 900 s
    }), {})

    manage = optional(object({
      cpu     = optional(string, "1")
      memory  = optional(string, "2Gi")
      timeout = optional(string, "3600s")
    }), {})
  })

  validation {
    condition     = can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$", var.butterfly_config.hostname))
    error_message = "butterfly_config.hostname must be a lowercase fully-qualified domain name, e.g. butterfly.example.com."
  }

  validation {
    condition     = contains(["dev", "test", "stag", "prod"], var.butterfly_config.environment)
    error_message = "butterfly_config.environment must be one of dev, test, stag, prod (the app refuses anything else)."
  }

  validation {
    condition     = var.butterfly_config.sudo == null || length(try(var.butterfly_config.sudo.allowed_emails, [])) > 0
    error_message = "butterfly_config.sudo.allowed_emails must list at least one address; leave sudo null to disable it."
  }

  validation {
    condition     = contains(["lb", "iam"], var.butterfly_config.server.access_mode)
    error_message = "butterfly_config.server.access_mode must be \"lb\" (ingress internal+LB, invoker IAM disabled) or \"iam\" (ingress all, invoker IAM enforced — smoke-test via gcloud run services proxy)."
  }

  validation {
    condition     = alltrue([for w in values(var.butterfly_config.workers) : contains(["pool", "service"], w.mode) && contains(["GA", "BETA"], w.launch_stage)])
    error_message = "butterfly_config.workers[*]: mode must be \"pool\" (Cloud Run worker pool) or \"service\" (v2 service fallback); launch_stage GA or BETA."
  }

  validation {
    condition     = length(var.butterfly_config.workers) >= 1 && alltrue([for k in keys(var.butterfly_config.workers) : can(regex("^[a-z][a-z0-9-]{0,14}$", k))])
    error_message = "butterfly_config.workers needs at least one class; class names are lowercase letters, digits and hyphens, 1–15 characters, starting with a letter (they become worker pool names `<name>-worker-<class>` and the DATAFOLD_WORKER_POOL value)."
  }

  validation {
    condition     = alltrue([for w in values(var.butterfly_config.workers) : w.instances >= 1 && floor(w.instances) == w.instances])
    error_message = "butterfly_config.workers[*].instances must be a whole number ≥ 1: a class runs exactly that many floor workers, and Cloud Run has no burst workers yet, so a class at zero would leave its queues unserved. Remove the class from the map to retire it."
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
    error_message = "butterfly_config.workers: a queue may be served by one class only (and listed once); two classes dequeuing the same queue would split its disk-bound work across slots."
  }

  # The scheduler class: exactly one class serves `io`, either the single
  # class with `queues = null` (it serves every stock queue) or the one class
  # whose `queues` names it. That class also serves `orchestration`
  # (orchestration parents dispatch their children with get_queue(io)), and
  # it must always have a floor worker, because only floors fire the crons.
  # Every class has floors on Cloud Run (instances ≥ 1 above) and none
  # bursts, so the floor half needs no condition of its own here.
  validation {
    condition = length([
      for w in values(var.butterfly_config.workers) : w
      if w.queues == null || contains([for e in(w.queues == null ? [] : split(",", w.queues)) : trimspace(split(":", e)[0])], "io")
      ]) == 1 && alltrue([
      for w in values(var.butterfly_config.workers) :
      w.queues == null || contains([for e in(w.queues == null ? [] : split(",", w.queues)) : trimspace(split(":", e)[0])], "orchestration")
      if w.queues == null || contains([for e in(w.queues == null ? [] : split(",", w.queues)) : trimspace(split(":", e)[0])], "io")
    ])
    error_message = "butterfly_config.workers: exactly one class (the scheduler class) must serve `io`: either a single class with queues = null, or the one class whose queues name `io`. That class must also name `orchestration` (orchestration parents dispatch their children onto io), e.g. queues = \"io,orchestration,monitors\"."
  }

  validation {
    condition     = var.butterfly_config.server.instances >= 1 && floor(var.butterfly_config.server.instances) == var.butterfly_config.server.instances
    error_message = "butterfly_config.server.instances must be a whole number ≥ 1: the server runs exactly that many instances (min = max)."
  }

  validation {
    condition = alltrue([
      for r in concat([var.butterfly_config.server, var.butterfly_config.migrate, var.butterfly_config.manage], values(var.butterfly_config.workers)) :
      contains(["1", "2", "4", "6", "8"], r.cpu) && can(regex("^[0-9]+(Gi|Mi)$", r.memory))
    ])
    error_message = "butterfly_config.{server,workers[*],migrate,manage}: cpu must be one of \"1\",\"2\",\"4\",\"6\",\"8\" and memory of the form <n>Gi or <n>Mi."
  }

  validation {
    condition = alltrue([
      for r in concat([var.butterfly_config.server, var.butterfly_config.migrate, var.butterfly_config.manage], values(var.butterfly_config.workers)) : (
        # memory in MiB
        (endswith(r.memory, "Gi") ? tonumber(regex("^([0-9]+)", r.memory)[0]) * 1024 : tonumber(regex("^([0-9]+)", r.memory)[0])) <= 32768
        && (endswith(r.memory, "Gi") ? tonumber(regex("^([0-9]+)", r.memory)[0]) * 1024 : tonumber(regex("^([0-9]+)", r.memory)[0])) >= 512
        && tonumber(r.cpu) >= (
          (endswith(r.memory, "Gi") ? tonumber(regex("^([0-9]+)", r.memory)[0]) * 1024 : tonumber(regex("^([0-9]+)", r.memory)[0])) > 24576 ? 8 :
          (endswith(r.memory, "Gi") ? tonumber(regex("^([0-9]+)", r.memory)[0]) * 1024 : tonumber(regex("^([0-9]+)", r.memory)[0])) > 16384 ? 6 :
          (endswith(r.memory, "Gi") ? tonumber(regex("^([0-9]+)", r.memory)[0]) * 1024 : tonumber(regex("^([0-9]+)", r.memory)[0])) > 8192 ? 4 :
          (endswith(r.memory, "Gi") ? tonumber(regex("^([0-9]+)", r.memory)[0]) * 1024 : tonumber(regex("^([0-9]+)", r.memory)[0])) > 4096 ? 2 : 1
        )
        && (endswith(r.memory, "Gi") ? tonumber(regex("^([0-9]+)", r.memory)[0]) * 1024 : tonumber(regex("^([0-9]+)", r.memory)[0])) >= (tonumber(r.cpu) >= 6 ? 4096 : tonumber(r.cpu) >= 4 ? 2048 : 512)
      )
    ])
    error_message = "butterfly_config.{server,workers[*],migrate,manage}: cpu/memory is not a valid Cloud Run combination (512 MiB–32 GiB; > 4 GiB needs ≥ 2 vCPU, > 8 GiB ≥ 4, > 16 GiB ≥ 6, > 24 GiB ≥ 8; 4 vCPU needs ≥ 2 GiB, 6–8 vCPU ≥ 4 GiB)."
  }
}

variable "lb_config" {
  description = "Global external Application Load Balancer (EXTERNAL_MANAGED) in front of the server's serverless NEG: static IPv4, request logging, TLS policy on the HTTPS proxy. The request timeout for serverless NEG backends is the Cloud Run service's (butterfly_config.server.request_timeout)."
  type = object({
    ssl_policy_profile = optional(string, "MODERN")
    ssl_policy_min_tls = optional(string, "TLS_1_2")
    log_sample_rate    = optional(number, 1.0)
  })
  default = {}

  validation {
    condition     = contains(["COMPATIBLE", "MODERN", "RESTRICTED"], var.lb_config.ssl_policy_profile) && contains(["TLS_1_0", "TLS_1_1", "TLS_1_2"], var.lb_config.ssl_policy_min_tls)
    error_message = "lb_config: ssl_policy_profile must be COMPATIBLE, MODERN or RESTRICTED; ssl_policy_min_tls TLS_1_0, TLS_1_1 or TLS_1_2."
  }
}

variable "certificate_config" {
  description = <<-EOT
    The certificate on the load balancer's HTTPS proxy. **TLS is mandatory**
    (:80 is a permanent redirect to https) and **this module manages no
    DNS**: create the hostname's A record from `terraform output dns_records`
    in whatever DNS you use. Two sources:

    - `source = "managed"` (default): a Google-managed certificate for
      `butterfly_config.hostname`, created here. It goes ACTIVE 15–60 min
      after the A record resolves to the load balancer IP; until then :443
      answers TLS errors (expected — never a reason to open plain HTTP).
    - `source = "imported"`: a certificate obtained outside Terraform and
      uploaded as a global `compute ssl-certificate` in `project_id`
      (README → "Operations"), passed as `name`; the private key never
      enters Terraform state. Renewal = upload a new one, change `name`,
      apply.
  EOT
  type = object({
    source = optional(string, "managed") # "managed" | "imported"
    name   = optional(string)            # source = "imported" only
  })
  default = {}

  validation {
    condition     = contains(["managed", "imported"], var.certificate_config.source)
    error_message = "certificate_config.source must be \"managed\" (Google-managed certificate for the hostname, created here) or \"imported\" (name of an existing global compute ssl-certificate)."
  }

  validation {
    condition     = var.certificate_config.source == "imported" ? var.certificate_config.name != null : var.certificate_config.name == null
    error_message = "certificate_config: source = \"imported\" needs `name`; source = \"managed\" must not set `name` (the module creates the certificate)."
  }
}

variable "otel_config" {
  description = <<-EOT
    Logs and OpenTelemetry. Butterfly always writes its logs to stdout as one
    JSON object per line, shaped like an OTel log record; Cloud Logging (the Cloud Run log stream) collects
    them with no setting here. OTLP export of logs, metrics and traces happens
    only when an endpoint is set, and is configured entirely by the standard
    OTEL_* variables (no vendor agent, no Datafold-specific flags).

    - `endpoint`: OTEL_EXPORTER_OTLP_ENDPOINT, normally a collector you run
      (http/protobuf, port 4318, unless `env` says otherwise). null = nothing
      is exported; logs stay in Cloud Logging only.
    - `headers_secret`: creates a secret `<name>-otel-headers (Secret Manager)` injected as
      OTEL_EXPORTER_OTLP_HEADERS (`key=value,key=value`, e.g. a vendor
      ingestion key). It starts as a `REPLACE_ME` placeholder Terraform never
      overwrites: set the real value by hand (outputs.commands), then roll the
      services. Only needed when the endpoint wants credentials.
    - `resource_attributes`: merged over the module's defaults
      `deployment.environment.name` = butterfly_config.environment and
      `datafold.deployment` = var.name. The app emits only process facts and
      leaves the deployment's attributes to a collector; this module runs no
      collector, so it sets them through OTEL_RESOURCE_ATTRIBUTES. They also
      appear in the `resource` field of every stdout line.
    - `env`: any other OTEL_* variable, e.g. `OTEL_LOGS_EXPORTER = "otlp"`
      (stop the stdout copy once the collector receives the logs),
      `OTEL_EXPORTER_OTLP_PROTOCOL = "grpc"`, `OTEL_TRACES_SAMPLER`,
      `OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE = "DELTA"` (Datadog).
  EOT
  type = object({
    endpoint            = optional(string)
    headers_secret      = optional(bool, false)
    resource_attributes = optional(map(string), {})
    env                 = optional(map(string), {})
  })
  default = {}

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

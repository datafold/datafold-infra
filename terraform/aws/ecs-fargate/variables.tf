# Typed settings: one `*_config` object per concern, with every default
# declared once inside `optional()` so callers only pass overrides. The GCP
# (Cloud Run) and Azure (Container Apps) modules in this repository expose the
# same surface where the platforms allow it.
#
# Region and credentials come from the caller's `aws` provider; this module
# declares no provider configuration of its own.

variable "name" {
  description = "Prefix for every resource name (VPC, cluster, ALB, target group, RDS identifier, secret path, log group, IAM roles). Lowercase letters, digits and hyphens, at most 20 characters (ALB and target group names are capped at 32)."
  type        = string
  default     = "butterfly"

  validation {
    condition     = can(regex("^[a-z]([a-z0-9-]{0,18}[a-z0-9])?$", var.name))
    error_message = "name must start with a lowercase letter, contain only lowercase letters, digits and hyphens, not end with a hyphen, and be at most 20 characters."
  }
}

variable "tags" {
  description = "Tags added to every taggable resource this module creates. Prefer setting `default_tags` on the caller's provider as well, so resources created by the nested community modules are covered too."
  type        = map(string)
  default     = {}
}

variable "network_config" {
  description = <<-EOT
    Where the ALB, the tasks and RDS live.

    `create = true` (default): the module creates its own VPC. Public subnets
    carry the ALB and the NAT gateway(s); tasks and RDS sit in the private
    ones. `azs = null` picks the first N available zones of the provider's
    region, N = number of subnets. Pick a `vpc_cidr` that does not collide
    with networks you will peer with.

    `create = false`: a VPC someone else owns. The module reads the VPC and
    its subnets and changes nothing in them (no VPC, subnet, route table,
    NAT or internet gateway, VPC endpoint). Pass `vpc_id`,
    `private_subnet_ids` (tasks and RDS) and `alb_subnet_ids` (the ALB), two
    AZs or more each. Egress follows the VPC's own routing: the tasks need a
    path to ECR, Secrets Manager and CloudWatch Logs at boot, and to the LLM
    APIs, git hosts and data warehouses the app uses. The CIDR-based
    settings (vpc_cidr, azs, public_subnets, private_subnets,
    single_nat_gateway) are ignored.

    `internal` (default: `!create`): the ALB gets no public address and is
    reached from inside the network; set `alb_config.ingress_cidrs` to the
    ranges your users come from. A hostname in private DNS cannot pass ACM's
    DNS validation, so an internal ALB usually takes
    `certificate_config.source = "imported"`.

    `single_az = true` (default) runs everything that holds state or does
    work in the first AZ: the ECS tasks (first private subnet only), the RDS
    instance and, with `create`, the one NAT gateway. Simpler and no
    cross-AZ data transfer, but an AZ outage takes Butterfly down. AWS still
    requires two AZs for the ALB and the RDS subnet group, so the second
    private subnet stays otherwise empty. `single_az = false` spreads the
    tasks over every private subnet; combine it with
    `single_nat_gateway = false` (create only) and
    `database_config.multi_az = true` for a zone-resilient setup.
  EOT
  type = object({
    create = optional(bool, true)

    # create = true
    vpc_cidr           = optional(string, "10.60.0.0/16")
    azs                = optional(list(string)) # null → first N available AZs in the region
    public_subnets     = optional(list(string), ["10.60.0.0/24", "10.60.1.0/24"])
    private_subnets    = optional(list(string), ["10.60.10.0/24", "10.60.11.0/24"])
    single_nat_gateway = optional(bool, true) # false = one NAT gateway per AZ (more resilient, more expensive)

    # create = false
    vpc_id             = optional(string)
    private_subnet_ids = optional(list(string)) # tasks and RDS; with single_az the first one is the zone
    alb_subnet_ids     = optional(list(string))

    internal  = optional(bool) # null → !create
    single_az = optional(bool, true)
  })
  default = {}

  validation {
    condition     = !var.network_config.create || !var.network_config.single_az || var.network_config.single_nat_gateway
    error_message = "network_config: single_az = true needs single_nat_gateway = true (one NAT gateway, in the first AZ)."
  }

  validation {
    condition = (
      var.network_config.create
      ? var.network_config.vpc_id == null && var.network_config.private_subnet_ids == null && var.network_config.alb_subnet_ids == null
      : var.network_config.vpc_id != null && length(coalesce(var.network_config.private_subnet_ids, [])) >= 2 && length(coalesce(var.network_config.alb_subnet_ids, [])) >= 2
    )
    error_message = "network_config: create = false needs `vpc_id` and at least two each of `private_subnet_ids` and `alb_subnet_ids` (the ALB and the RDS subnet group need two AZs); with create = true the module builds the VPC, so vpc_id, private_subnet_ids and alb_subnet_ids must be unset."
  }

  validation {
    condition = (
      (var.network_config.vpc_id == null || can(regex("^vpc-[0-9a-f]+$", var.network_config.vpc_id)))
      && alltrue([for id in concat(coalesce(var.network_config.private_subnet_ids, []), coalesce(var.network_config.alb_subnet_ids, [])) : can(regex("^subnet-[0-9a-f]+$", id))])
    )
    error_message = "network_config: vpc_id must be a VPC id (vpc-…), and private_subnet_ids and alb_subnet_ids subnet ids (subnet-…)."
  }

  validation {
    condition     = length(var.network_config.public_subnets) == length(var.network_config.private_subnets) && length(var.network_config.public_subnets) >= 2
    error_message = "network_config: public_subnets and private_subnets need the same number of CIDRs (one per AZ), at least two (the ALB and the RDS subnet group need two AZs)."
  }

  validation {
    condition     = var.network_config.azs == null || try(length(var.network_config.azs) == length(var.network_config.public_subnets), false)
    error_message = "network_config.azs, when set, needs one AZ per subnet CIDR."
  }

  validation {
    condition     = can(cidrhost(var.network_config.vpc_cidr, 0))
    error_message = "network_config.vpc_cidr must be a valid IPv4 CIDR."
  }
}

variable "database_config" {
  description = <<-EOT
    RDS for PostgreSQL. Private subnets only, the security group admits the
    task security group only, direct connections on 5432. Do not put RDS
    Proxy or any other transaction-pooling layer in front: DBOS (the app's
    workflow engine) needs session-scoped connections. The master user owns
    the one database; its password is a random_password kept in Terraform
    state, because the app needs a static credential (no IAM token auth, no
    rotation).

    Storage is always encrypted. `kms_key_arn = null` uses the AWS-managed
    `aws/rds` key; set it to a customer-managed key (full key ARN, same
    region) when policy requires one. The key policy must let the account
    use it for RDS. Changing it on an existing instance replaces the
    instance, and with it the database.
  EOT
  type = object({
    engine_version        = optional(string, "17") # major only → RDS picks the current minor; auto_minor_version_upgrade keeps it moving
    family                = optional(string, "postgres17")
    instance_class        = optional(string, "db.t4g.medium")
    allocated_storage     = optional(number, 50)
    max_allocated_storage = optional(number, 200)
    storage_type          = optional(string, "gp3")
    multi_az              = optional(bool, false)
    kms_key_arn           = optional(string) # null → the AWS-managed aws/rds key

    backup_retention_period = optional(number, 7)
    backup_window           = optional(string, "04:00-05:00")         # UTC
    maintenance_window      = optional(string, "Sun:06:00-Sun:07:00") # UTC
    deletion_protection     = optional(bool, true)
    skip_final_snapshot     = optional(bool, false)

    username      = optional(string, "butterfly") # not `user` (reserved by the engine)
    database_name = optional(string, "butterfly")

    # Parameter group. max_connections is static → pending-reboot; the group
    # is attached at creation so the first boot already has it.
    max_connections                     = optional(number, 400)
    idle_in_transaction_session_timeout = optional(number, 0)

    performance_insights_enabled = optional(bool, false)
    ca_cert_identifier           = optional(string, "rds-ca-rsa2048-g1")
    log_retention_in_days        = optional(number, 14)
  })
  default = {}

  validation {
    condition     = !(var.database_config.multi_az && var.network_config.single_az)
    error_message = "database_config.multi_az = true puts a standby in a second AZ; set network_config.single_az = false as well."
  }

  validation {
    condition     = tonumber(split(".", var.database_config.engine_version)[0]) >= 15
    error_message = "database_config.engine_version must be PostgreSQL 15 or newer (the app needs PG ≥ 15)."
  }

  validation {
    condition     = var.database_config.kms_key_arn == null || can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/(mrk-)?[0-9a-f-]+$", var.database_config.kms_key_arn))
    error_message = "database_config.kms_key_arn must be a KMS key ARN (arn:aws:kms:<region>:<account>:key/<id>, multi-Region mrk-<id> included), not an alias: RDS stores the ARN it is given."
  }

  validation {
    condition     = var.database_config.max_connections >= 400
    error_message = "database_config.max_connections must be at least 400: each server process holds a pool of ~210 connections, plus the worker pools."
  }
}

variable "registry_config" {
  description = <<-EOT
    Where Fargate pulls the Butterfly image from. The module creates no
    repository: you own the registry and put the image there (README →
    "Mirror the image into ECR").

    - ECR in the same account: works as-is (the execution role has the AWS
      managed `AmazonECSTaskExecutionRolePolicy`, which can pull from any ECR
      repository in the account).
    - ECR in another account: works once that repository's policy allows
      `ecr:BatchGetImage` / `ecr:GetDownloadUrlForLayer` for the
      `iam_roles.execution` role ARN (an output of this module).
    - A public registry: works as-is through the NAT gateway.
    - A private non-ECR registry (registry credentials): not supported yet.
  EOT
  type = object({
    repository_url = string # <registry host>/<repository> without a tag, e.g. 123456789012.dkr.ecr.us-east-1.amazonaws.com/butterfly
    tag            = string
  })

  validation {
    condition     = can(regex("^[a-z0-9.-]+(:[0-9]+)?/[a-z0-9._/-]+$", var.registry_config.repository_url))
    error_message = "registry_config.repository_url must be <registry host>/<repository> without a tag (e.g. 123456789012.dkr.ecr.us-east-1.amazonaws.com/butterfly)."
  }

  validation {
    condition     = trimspace(var.registry_config.tag) != ""
    error_message = "registry_config.tag must not be empty."
  }
}

variable "butterfly_config" {
  description = <<-EOT
    The application. `create_services = false` on the first apply builds
    network + RDS + secrets + cluster + task definitions + ALB only; run the
    migrate task (output `commands.migrate`), then flip to true and apply
    again for the server and worker services.

    Sizing is in Fargate units (cpu 1024 = 1 vCPU, memory in MiB) and must be
    a valid Fargate combination; the validation below checks the ranges.

    `forwarded_allow_ips` is the trusted-proxy range for X-Forwarded-*. It
    defaults to the VPC's CIDR (with network_config.create = false, every
    CIDR associated with the existing VPC, comma-separated): the ALB connects to the task from its ENIs
    in the ALB subnets. There is no plain-HTTP path: `DATAFOLD_ENFORCE_HTTPS`
    is always true and the ALB's :80 only redirects (see certificate_config).

    `sudo` enables the Datafold-internal admin panel (Google OAuth). Leave it
    null unless Datafold asked you to: no OAuth secrets are created and no
    sudo env vars are set.

    Scaling (README → "Scaling"):
    - `server`: a fixed number of tasks, `instances` (default 1), which
      Terraform owns. Every server task may open ~210 database connections;
      size `database_config.max_connections` for them.
    - `workers`: worker *classes* keyed by name, each serving its own
      `queues`. Every class is one ECS service (`<name>-worker-<class>`) of
      `instances` floor workers (default 1): a fixed count that Terraform
      owns. Every task of a class runs the class's queue slots, memory and
      warehouse load. The default is three classes split by what their work
      consumes, so a diff that runs out of memory stops only a `diffs` task:
      `scheduler`, `diffs` and `thunderbolt`. Setting `workers` replaces the
      whole map. One class with `queues = null` serves every non-explicit
      queue. With more than one class, every class names its queues, the
      lists are disjoint, and together they must cover every queue the app
      enqueues onto. Exactly one class (the scheduler class) serves `io`,
      and a class that names `io` names `orchestration` too. ECS has no
      burst workers yet: they come with a later Butterfly build
      (README → "Scaling").
    - `environments` (null = off; README → "Environments") is where agent
      environments run. Fargate cannot build the sandbox ("cell") an
      environment runs commands in, so with it set every environment host goes
      to the `environments` queue, and the service
      `<name>-burst-environments` keeps `hosts` workers for it, each in an ECS
      isolated task (a microVM with its own kernel) on ECS Managed Instances.
      One worker serves one organisation's host, so `hosts` counts
      organisations, not capacity: a deployment with one organisation keeps 1
      and sizes its host with `cpu` and `memory`. The hosts run all day, and
      a host's disk is 20 GiB whatever its size.
  EOT
  type = object({
    hostname            = string                   # public hostname, e.g. butterfly.example.com
    create_services     = optional(bool, false)    # phase 1: false; after migrate: true
    forwarded_allow_ips = optional(string)         # null → the VPC's CIDR(s)
    environment         = optional(string, "prod") # DATAFOLD_ENV: dev|test|stag|prod — gates app behaviour (prod: host not editable via API); also the default deployment.environment.name (otel_config)
    log_level           = optional(string, "INFO")
    extra_env_vars      = optional(map(string), {})

    sudo = optional(object({
      allowed_emails = list(string)
    }))

    server = optional(object({
      cpu          = optional(number, 2048)
      memory       = optional(number, 8192)
      instances    = optional(number, 1) # fixed task count (service desired_count); each task may open ~210 database connections
      web_workers  = optional(number, 4)
      stop_timeout = optional(number, 30)
    }), {})

    # The environments pool: one isolated task per environment host.
    environments = optional(object({
      hosts          = optional(number, 1)                    # workers kept running, one organisation's host each: the service's desired_count, fixed and Terraform-owned
      cpu            = optional(number, 2048)                 # of a host's task; 2048 / 16384 is the app's Kubernetes environments burst. The disk is 20 GiB, fixed by ECS
      memory         = optional(number, 16384)                # MiB
      instance_types = optional(list(string), ["r7i.xlarge"]) # what ECS may launch for them: 4 vCPUs or more (a sandbox cannot use an instance's first core), Nitro Enclaves capable
      stop_timeout   = optional(number, 780)                  # SIGTERM → the host saves every loaded environment (up to 660 s) before it stops
    }))

    # Worker classes, one ECS service each. The attribute defaults below apply
    # to a class you define; the default map sizes each class for its work.
    workers = optional(map(object({
      queues                = optional(string)    # DATAFOLD_DBOS_QUEUES: "queue[:slots],…"; null = every non-explicit queue (only with a single class)
      instances             = optional(number, 1) # floor workers: the service's desired_count, fixed and Terraform-owned, ≥ 1
      cpu                   = optional(number, 2048)
      memory                = optional(number, 16384)
      ephemeral_storage_gib = optional(number, 100) # backs the writable layer → /data, /var/lib/datafold (owned by UID 1000 in the image); per task, gone with the task
      liveness_port         = optional(number, 8091)
      stop_timeout          = optional(number, 120) # Fargate maximum; SIGTERM → up to 90 s drain inside
      })), {
      # Crons, short work, the parents that mostly wait, and KG builds.
      scheduler = { queues = "io,orchestration,monitors,compute,highmem", cpu = 2048, memory = 8192, ephemeral_storage_gib = 30 }
      # Every diff: 2 + 1 diff slots share 30 GiB (~7.8 GiB each), and 200 GiB of spill.
      diffs = { queues = "storage,storagehigh,warehouse", cpu = 4096, memory = 30720, ephemeral_storage_gib = 200 }
      # Thunderbolt agent runs (8 at once) and goal runs; a repo clone each.
      thunderbolt = { queues = "thunderbolt,ci", cpu = 2048, memory = 16384, ephemeral_storage_gib = 50 }
    })

    migrate = optional(object({
      cpu    = optional(number, 1024)
      memory = optional(number, 2048)
    }), {})
  })

  validation {
    condition     = can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,}$", var.butterfly_config.hostname))
    error_message = "butterfly_config.hostname must be a lowercase DNS name such as butterfly.example.com (no scheme, no path)."
  }

  validation {
    condition     = contains(["dev", "test", "stag", "prod"], var.butterfly_config.environment)
    error_message = "butterfly_config.environment must be one of dev, test, stag, prod (the app raises on anything else)."
  }

  validation {
    condition     = var.butterfly_config.sudo == null || try(length(var.butterfly_config.sudo.allowed_emails) > 0, false)
    error_message = "butterfly_config.sudo.allowed_emails must list at least one address; leave sudo null to disable the admin panel."
  }

  validation {
    condition = alltrue([
      for r in concat([{ cpu = var.butterfly_config.server.cpu, memory = var.butterfly_config.server.memory }, { cpu = var.butterfly_config.migrate.cpu, memory = var.butterfly_config.migrate.memory }], [for w in values(var.butterfly_config.workers) : { cpu = w.cpu, memory = w.memory }]) :
      contains(keys({ "256" = [512, 2048], "512" = [1024, 4096], "1024" = [2048, 8192], "2048" = [4096, 16384], "4096" = [8192, 30720], "8192" = [16384, 61440], "16384" = [32768, 122880] }), tostring(r.cpu))
      && r.memory >= { "256" = [512, 2048], "512" = [1024, 4096], "1024" = [2048, 8192], "2048" = [4096, 16384], "4096" = [8192, 30720], "8192" = [16384, 61440], "16384" = [32768, 122880] }[tostring(r.cpu)][0]
      && r.memory <= { "256" = [512, 2048], "512" = [1024, 4096], "1024" = [2048, 8192], "2048" = [4096, 16384], "4096" = [8192, 30720], "8192" = [16384, 61440], "16384" = [32768, 122880] }[tostring(r.cpu)][1]
      && (r.cpu < 1024 || r.memory % 1024 == 0)
    ])
    error_message = "butterfly_config.{server,workers[*],migrate}: cpu/memory is not a valid Fargate combination (cpu ∈ 256…16384; memory range per cpu: 256→512-2048, 512→1024-4096, 1024→2048-8192, 2048→4096-16384, 4096→8192-30720 in 1024 steps, 8192→16384-61440, 16384→32768-122880)."
  }

  validation {
    condition     = var.butterfly_config.server.instances >= 1 && floor(var.butterfly_config.server.instances) == var.butterfly_config.server.instances
    error_message = "butterfly_config.server.instances must be a whole number ≥ 1: the server boots in 40–60 s, so zero tasks would time out every request."
  }

  validation {
    condition     = length(var.butterfly_config.workers) >= 1 && alltrue([for k in keys(var.butterfly_config.workers) : can(regex("^[a-z][a-z0-9-]{0,14}$", k))])
    error_message = "butterfly_config.workers needs at least one class; class names are lowercase letters, digits and hyphens, 1–15 characters, starting with a letter (they become service names `<name>-worker-<class>` and the DATAFOLD_WORKER_POOL value)."
  }

  validation {
    condition     = alltrue([for w in values(var.butterfly_config.workers) : w.instances >= 1 && floor(w.instances) == w.instances])
    error_message = "butterfly_config.workers[*].instances must be a whole number ≥ 1: ECS has no burst workers yet, so a class with no task serves nothing. To retire a class, remove it from the map and move its queues to another class."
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
    error_message = "butterfly_config.workers: a queue may be served by one class only (and listed once); two classes dequeuing the same queue would each run it with their own slots and size. Keep each queue in one class."
  }

  # The scheduler class: the one class that serves `io`, either by
  # `queues = null` (every queue) or by naming it. Every floor worker fires the
  # crons; `orchestration` goes with `io` because its parents start their
  # children on `io`, which a worker can only do for a queue it serves. Its
  # instances ≥ 1 already holds for every class (above).
  validation {
    condition = (
      length([
        for w in values(var.butterfly_config.workers) : w
        if w.queues == null || contains([for e in split(",", coalesce(w.queues, "-")) : trimspace(split(":", e)[0])], "io")
      ]) == 1
      && alltrue([
        for w in values(var.butterfly_config.workers) :
        w.queues == null || contains([for e in split(",", coalesce(w.queues, "-")) : trimspace(split(":", e)[0])], "orchestration")
        if w.queues == null || contains([for e in split(",", coalesce(w.queues, "-")) : trimspace(split(":", e)[0])], "io")
      ])
    )
    error_message = "butterfly_config.workers: exactly one class (the scheduler class) must serve `io`, by `queues = null` or by naming it, and a class that names `io` must also name `orchestration` (its parents start their children on `io`), e.g. scheduler = { queues = \"io,orchestration,monitors\" }."
  }

  validation {
    condition     = alltrue([for w in values(var.butterfly_config.workers) : w.ephemeral_storage_gib >= 21 && w.ephemeral_storage_gib <= 200])
    error_message = "butterfly_config.workers[*].ephemeral_storage_gib must be 21–200 (Fargate limits)."
  }

  validation {
    condition     = alltrue([for w in values(var.butterfly_config.workers) : w.stop_timeout <= 120]) && var.butterfly_config.server.stop_timeout <= 120
    error_message = "stop_timeout is capped at 120 s on Fargate."
  }

  # The environments pool (environments.tf).
  validation {
    condition     = var.butterfly_config.environments == null ? true : var.butterfly_config.environments.hosts >= 1 && floor(var.butterfly_config.environments.hosts) == var.butterfly_config.environments.hosts
    error_message = "butterfly_config.environments.hosts must be a whole number ≥ 1: the workers kept for environment hosts, one organisation's host each. To turn environments off, set environments = null."
  }

  validation {
    condition     = var.butterfly_config.environments == null ? true : var.butterfly_config.environments.cpu >= 256 && var.butterfly_config.environments.memory >= 2048 && length(var.butterfly_config.environments.instance_types) >= 1
    error_message = "butterfly_config.environments: cpu must be ≥ 256, memory ≥ 2048 (MiB), and instance_types must name at least one instance type."
  }

  validation {
    condition     = var.butterfly_config.environments == null ? true : var.butterfly_config.environments.stop_timeout >= 300 && var.butterfly_config.environments.stop_timeout <= 86400
    error_message = "butterfly_config.environments.stop_timeout must be between 300 and 86400 seconds: the host gets stop_timeout - 120 s, of which 60 s go to running commands and the rest to saving its environments. The default, 780, is what that save is sized for."
  }

  validation {
    condition = var.butterfly_config.environments == null ? true : (
      !contains(keys(var.butterfly_config.workers), "environments")
      && alltrue([for w in values(var.butterfly_config.workers) : !contains([for q in split(",", coalesce(w.queues, "-")) : trimspace(split(":", q)[0])], "environments")])
    )
    error_message = "butterfly_config.environments: no worker class may be named `environments` or name the `environments` queue. The pool's own service serves it, in isolated tasks; a Fargate worker cannot build a cell."
  }
}

variable "alb_config" {
  description = "The ALB: internet-facing in the public subnets, or internal in the given subnets (network_config.internal). `ingress_cidrs` may reach :80 and :443; set it to your users' ranges for an internal ALB. Target group :5000 health-checks /readyz (bounded SELECT 1). Long idle timeout because diff/agent requests can run for minutes."
  type = object({
    ingress_cidrs                     = optional(list(string), ["0.0.0.0/0"])
    idle_timeout                      = optional(number, 900)
    deletion_protection               = optional(bool, false)
    ssl_policy                        = optional(string, "ELBSecurityPolicy-TLS13-1-2-2021-06")
    health_check_grace_period_seconds = optional(number, 120) # server boot is 40–60 s
    deregistration_delay              = optional(number, 30)
    hsts_header                       = optional(string, "max-age=31536000; includeSubDomains") # Strict-Transport-Security added by the :443 listener
  })
  default = {}
}

variable "certificate_config" {
  description = <<-EOT
    The certificate on the ALB's :443 listener. **TLS is mandatory** (:80 is a
    permanent 301) and **this module manages no DNS**: you create the
    hostname's alias record and any validation record yourself, from
    `terraform output dns_records`. Two sources:

    - `source = "managed"` (default): ACM requests a DNS-validated certificate
      for `butterfly_config.hostname`. The apply **pauses** at
      `aws_acm_certificate_validation` (up to `validation_timeout`) until the
      validation CNAME exists — apply with
      `-target=module.<name>.aws_acm_certificate.this` first to get the CNAME
      out cleanly (README → "Deployment flow").
    - `source = "imported"`: a certificate obtained outside Terraform
      (certbot, another ACM request, …) already in ACM in the same region,
      passed as `arn`. No ACM request is made here.
  EOT
  type = object({
    source             = optional(string, "managed") # "managed" | "imported"
    arn                = optional(string)            # source = "imported" only
    validation_timeout = optional(string, "45m")     # source = "managed": how long the apply waits for ISSUED
  })
  default = {}

  validation {
    condition     = contains(["managed", "imported"], var.certificate_config.source)
    error_message = "certificate_config.source must be \"managed\" (ACM requests the certificate for the hostname here) or \"imported\" (pass the ARN of a certificate already in ACM)."
  }

  validation {
    condition     = var.certificate_config.source == "imported" ? var.certificate_config.arn != null : var.certificate_config.arn == null
    error_message = "certificate_config: source = \"imported\" needs `arn`; source = \"managed\" must not set `arn` (the module creates the certificate)."
  }

  validation {
    condition     = var.certificate_config.arn == null || can(regex("^arn:aws[a-z-]*:acm:[a-z0-9-]+:[0-9]{12}:certificate/[0-9a-f-]+$", var.certificate_config.arn))
    error_message = "certificate_config.arn must be an ACM certificate ARN (it must live in the same region as the ALB)."
  }
}

variable "secrets_config" {
  description = "Secrets Manager. The recovery window keeps a deleted secret restorable (and its name reserved) for that many days; set 0 for throwaway environments, or use `aws secretsmanager delete-secret --force-delete-without-recovery` before recreating with the same `name`."
  type = object({
    recovery_window_in_days = optional(number, 7)
  })
  default = {}
}

variable "log_config" {
  description = "CloudWatch log group `/ecs/<name>` for every role (stream prefix = role, `otel` for the collector): `retention_in_days`."
  type = object({
    retention_in_days = optional(number, 14)
  })
  default = {}
}

variable "exec_config" {
  description = <<-EOT
    ECS Exec (`aws ecs execute-command`, the `commands.server_shell` and
    `worker_commands.<class>.shell` outputs) is always on. CloudTrail records
    who opened a session, on which task and container, and the first command;
    this setting decides whether what happens inside the session is recorded
    too.

    - `session_logging = true` (default): every session's terminal output is
      written to its own log group, `/ecs/<name>/exec`, encrypted with a KMS
      key the module creates (the cluster's encryption setting for Exec logs
      requires a customer managed key). Reading it takes `kms:Decrypt` on that key besides the Logs
      permissions, which `ReadOnlyAccess` does not carry: in practice the
      account's administrators, who can read the module's secrets anyway.
      Whatever a session prints is in that log, so never print a secret in a
      session (`printenv` shows the database URL and the encryption key), and
      type secrets only at a prompt that does not echo them.
    - `session_logging = false`: logging is explicitly `NONE`; CloudTrail is
      the only record. The log group and its key stay, so sessions recorded
      earlier remain readable until their retention ends.
    - `retention_in_days`: how long the session log is kept.
  EOT
  type = object({
    session_logging   = optional(bool, true)
    retention_in_days = optional(number, 365)
  })
  default = {}
}

variable "otel_config" {
  description = <<-EOT
    Logs and OpenTelemetry. Butterfly always writes its logs to stdout as one
    JSON object per line, shaped like an OTel log record; CloudWatch Logs (awslogs driver, log_config) collects
    them with no setting here. OTLP export of logs, metrics and traces happens
    only when an endpoint is set, and is configured entirely by the standard
    OTEL_* variables (no vendor agent, no Datafold-specific flags).

    OTLP export goes one of two ways, mutually exclusive:

    - `collector`: the module runs an OpenTelemetry Collector (one ECS
      service, `<name>-otel`, reachable inside the VPC as
      `otel.<name>.internal:4318`) and points every role's metrics at it
      (OTEL_EXPORTER_OTLP_METRICS_ENDPOINT). The collector remote-writes them
      to an Amazon Managed Service for Prometheus workspace the module
      creates, signing with its own task role (`aps:RemoteWrite` on that
      workspace only), no secret. Logs stay in CloudWatch Logs; traces and
      logs are not sent to it. The collector service is created on the
      first apply, whatever `butterfly_config.create_services` says, so it
      answers the migrate task too. `image` is the otelcol-contrib image (pulled
      from Docker Hub through the NAT gateway unless you mirror it); `cpu`
      and `memory` are Fargate units. `metrics_readers`: IAM principal ARNs
      (an account's `root`, a role or a user) put into the workspace's
      resource policy with the query actions, keyed by a name you choose.
      Principals of this account whose own policies allow `aps:QueryMetrics`
      (`ReadOnlyAccess`, administrators) need no entry.
    - `endpoint`: OTEL_EXPORTER_OTLP_ENDPOINT, normally a collector you run
      (http/protobuf, port 4318, unless `env` says otherwise). Logs, metrics
      and traces all go there.

    Neither = nothing is exported; logs stay in CloudWatch Logs only.

    - `headers_secret`: creates a secret `<name>/otel-headers (Secrets Manager)` injected as
      OTEL_EXPORTER_OTLP_HEADERS (`key=value,key=value`, e.g. a vendor
      ingestion key). It starts as a `REPLACE_ME` placeholder Terraform never
      overwrites: set the real value by hand (outputs.commands), then roll the
      services. Only needed when `endpoint` wants credentials.
    - `resource_attributes`: merged over the module's defaults
      `deployment.environment.name` = butterfly_config.environment and
      `datafold.deployment` = var.name. The app emits only process facts and
      leaves the deployment's attributes to a collector; the module sets them
      through OTEL_RESOURCE_ATTRIBUTES so they are there either way. With
      `collector` they are labels on every series. They also appear in the
      `resource` field of every stdout line.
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
      image           = optional(string, "otel/opentelemetry-collector-contrib:0.161.0")
      cpu             = optional(number, 256)
      memory          = optional(number, 512)
      metrics_readers = optional(map(string), {}) # name → IAM principal ARN
    }))
  })
  default = {}

  validation {
    condition     = var.otel_config.endpoint == null || var.otel_config.collector == null
    error_message = "otel_config: set `endpoint` (your own collector) or `collector` (the module runs one that sends metrics to Amazon Managed Service for Prometheus), not both."
  }

  # Null-guarded with a ternary, not `||`: Terraform 1.11 evaluates both sides.
  validation {
    condition = (var.otel_config.collector == null ? true :
      contains(lookup({ "256" = [512, 1024, 2048], "512" = [1024, 2048, 3072, 4096], "1024" = [2048, 3072, 4096, 5120, 6144, 7168, 8192] }, tostring(var.otel_config.collector.cpu), []), var.otel_config.collector.memory)
    )
    error_message = "otel_config.collector: cpu/memory must be a Fargate combination up to 1 vCPU: cpu 256 → memory 512, 1024 or 2048; 512 → 1024–4096; 1024 → 2048–8192 (in 1024 MiB steps)."
  }

  validation {
    condition = alltrue([
      for k, arn in(var.otel_config.collector == null ? {} : var.otel_config.collector.metrics_readers) :
      can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:(root|role/.+|user/.+)$", arn))
    ])
    error_message = "otel_config.collector.metrics_readers: each value is an IAM principal ARN: arn:aws:iam::<account>:root, …:role/<name> or …:user/<name>."
  }

  # extra_env_vars wins over the module's OTEL_* (locals.tf), so it is
  # checked too: either would send the metrics past the collector.
  validation {
    condition = var.otel_config.collector == null || (
      !contains(keys(var.otel_config.env), "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT")
      && !contains(keys(var.butterfly_config.extra_env_vars), "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT")
    )
    error_message = "With otel_config.collector, the module sets OTEL_EXPORTER_OTLP_METRICS_ENDPOINT to the collector; remove it from otel_config.env and butterfly_config.extra_env_vars."
  }

  # The module's collector listens on OTLP/HTTP only.
  validation {
    condition = var.otel_config.collector == null || alltrue([
      for k, v in merge(var.otel_config.env, var.butterfly_config.extra_env_vars) :
      lower(v) == "http/protobuf" if contains(["OTEL_EXPORTER_OTLP_PROTOCOL", "OTEL_EXPORTER_OTLP_METRICS_PROTOCOL"], k)
    ])
    error_message = "With otel_config.collector, OTEL_EXPORTER_OTLP_PROTOCOL and OTEL_EXPORTER_OTLP_METRICS_PROTOCOL must be unset or http/protobuf: the module's collector takes OTLP/HTTP only (grpc is for `endpoint`)."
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

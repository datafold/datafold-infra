# Butterfly on Azure Container Apps

Terraform module that runs **Datafold Butterfly** on Azure Container Apps
against Azure Database for PostgreSQL Flexible Server.

Butterfly is one container image with four roles: the web `server` (a
fixed number of instances), the `dbos_worker` (in classes: fixed floor
workers, plus optional burst workers that run to completion), the
`dbos_controller` that sizes the burst pools, and a one-shot `migrate` job.
All of them share one PostgreSQL database.

## What it deploys

| File | Resources |
|---|---|
| `rg.tf` | resource group (or an existing one), random suffix for globally-unique names |
| `network.tf` | VNet; `aca` subnet delegated to `Microsoft.App/environments`; `postgres` subnet delegated to `Microsoft.DBforPostgreSQL/flexibleServers`; NAT gateway with a static egress IP; private DNS zone for the database. Nothing with `network_config.create = false` ([Existing network](#existing-network)) |
| `postgres.tf` | (Not with `database_config.create = false`, [Bring your own database](#bring-your-own-database).) Flexible Server (PostgreSQL 17 by default) with VNet integration, no public access, TLS required, PgBouncer never enabled, optional HA, `prevent_destroy`; database; server parameters `max_connections`, `idle_in_transaction_session_timeout`, `azure.extensions`, `require_secure_transport` |
| `keyvault.tf` | RBAC Key Vault; Secrets Officer for the identity running Terraform (+120 s propagation wait); secrets `db-url`, `db-encryption-key` (`prevent_destroy`), `install-password`, and the two admin-panel OAuth placeholders when `sudo` is on |
| `identity.tf` | user-assigned identity for the apps and job; `Key Vault Secrets User`; `AcrPull` on your registry when `registry_config.acr_id` is set |
| `logs.tf` | Log Analytics workspace; the environment's diagnostic setting (console and system logs) |
| `telemetry.tf` | only with `otel_config.collector`: the collector app `<name>-otel`; Azure Monitor workspace; data collection endpoint and OTLP rule (azapi); `Monitoring Metrics Publisher` for the identity, `Monitoring Data Reader` for the identity running Terraform and each of `collector.metrics_readers` |
| `aca.tf` | Container Apps environment (workload profiles, VNet-integrated, external ingress, or internal with `network_config.internal`); job `<name>-migrate`; app `<name>-server` (`server.instances` replicas); per worker class an app `<name>-worker-<class>` (`instances` floor workers) and, with `burst`, an event-driven job `<name>-burst-<class>`; with any burst the pool controller app `<name>-controller`; all behind `create_services`. See [Scaling](#scaling) |
| `sandbox.tf` | only with `butterfly_config.environments`: the sandbox group `<name>-sandboxes` and its VNet connection (azapi); the sandbox's own identity `<name>-sandbox-id`, with a role on each secret the worker reads and `AcrPull` when `registry_config.acr_id` is set; `Container Apps SandboxGroup Data Owner` for the deployment's identity; the job `<name>-burst-environments`. With it `network.tf` adds the `sandboxes` subnet. See [Environments](#environments) |
| `custom_domain.tf` | hostname binding (behind `custom_domain_config.enabled`) with a platform-managed or an imported certificate |

The module manages **no DNS** and creates **no container registry**.

## Prerequisites

- An Azure subscription where you can create resources and role
  assignments (Owner, or Contributor + User Access Administrator). A
  dedicated subscription is recommended (clean blast radius and cost
  attribution) but not required.
- The resource providers `Microsoft.App`, `Microsoft.DBforPostgreSQL`,
  `Microsoft.OperationalInsights` and `Microsoft.ManagedIdentity` registered,
  plus `Microsoft.Insights` and `Microsoft.Monitor` with
  `otel_config.collector` — the examples let the azurerm provider do it.
- The Butterfly image in an Azure Container Registry (or a public registry,
  `pull_with_identity = false`). See [Operations](#import-the-image-into-acr).
  It must be a build from 2026-10-09 or later: worker pools
  (`DATAFOLD_WORKER_ROLE`, `DATAFOLD_WORKER_POOL`, the `dbos_controller`
  role) and a unique executor id per process when `DATAFOLD_EXECUTOR_ID` is
  unset are what this module's workers rely on.
- A hostname you control in a DNS zone you can write to.
- Terraform ≥ 1.11, azurerm 4.x (≥ 4.70), azapi 2.x (≥ 2.11; used only by
  `otel_config.collector` and `butterfly_config.environments`, but required
  either way), Azure CLI for the operations below.

## Usage

```hcl
module "butterfly" {
  source = "git::https://github.com/datafold/datafold-infra.git//terraform/azure/container-apps?ref=terraform-azure-container-apps-v0.4.2"

  location = "eastus2"

  registry_config = {
    login_server = "myregistry.azurecr.io"
    repository   = "datafold/butterfly"
    tag          = "<image tag>"
    acr_id       = "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.ContainerRegistry/registries/myregistry"
  }

  butterfly_config = {
    hostname        = "butterfly.example.com"
    create_services = false # phase 1
  }
}
```

A Terraform Registry address will replace the git source once the module is
published there. Complete, runnable configurations (provider block included)
are in [`examples/minimal`](examples/minimal) and
[`examples/complete`](examples/complete).

## Deployment flow

Three applies, each run after reading the plan.

1. **Infrastructure + migrate job** (`create_services = false`). Network,
   database (≈ 10 min), Key Vault and secrets, identity, environment, and the
   migrate job. If `acr_id` is not set, grant `AcrPull` to
   `outputs.identity.principal_id` on your registry now. With your own
   database, set `db-url` first ([Bring your own database](#bring-your-own-database)).
   Then run the job:

   ```sh
   $(terraform output -json commands | jq -r .migrate_start)
   $(terraform output -json commands | jq -r .migrate_status)   # until Succeeded
   ```

   Exit 100/101 in the job log mean lock wait/timeout: run it again. Exit 1
   means fix the cause first.

2. **Services** (`create_services = true`). Server and floor workers, and
   with a burst pool the controller and the burst jobs. The server is
   reachable at once on its platform FQDN with valid TLS (with an internal
   environment, only from inside the VNet):

   ```sh
   curl -s "$(terraform output -raw server_url)/livez"
   curl -s "$(terraform output -raw server_url)/readyz"
   ```

   Finish the installation with the install password
   (`terraform output -json commands | jq -r .install_password`).

3. **Custom domain** (`custom_domain_config.enabled = true`). Create the TXT
   and CNAME from `terraform output dns_records` in your zone, wait until
   they resolve, then apply. With `certificate.source = "managed"` the
   platform issues and renews a free certificate; with `"imported"` pass the
   id of a certificate you uploaded (see below).

Run the migrate job again before every image upgrade that carries
migrations: change `registry_config.tag`, apply, start the job, wait for
success. The apps roll to the new image on the same apply, so for
non-backward-compatible migrations upgrade in two steps. To copy, migrate and
deploy new builds on a schedule, refer to
[Operations → Import the image into ACR](#import-the-image-into-acr).

## Existing network

`network_config.create = false` deploys into a VNet that someone else owns,
for example another company's hub. The module **creates and changes
nothing in that network**: no VNet, subnet, delegation, NAT gateway, route
table, NSG, private DNS zone or VNet link. It only places two things in
subnets it is given: the Container Apps environment and, unless you
[bring your own database](#bring-your-own-database), the Flexible Server.
Everything else (resource group, Key Vault, identity, Log Analytics, the
apps) stays in your own resource group as usual.

The environment is internal by default in this mode
(`network_config.internal`): a private static IP in the `aca` subnet, no
public endpoint. The network owner's load balancer puts it on the
internet. Switching `internal` on an existing deployment replaces the
environment and every app in it.

```hcl
network_config = {
  create                       = false
  aca_subnet_id                = "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<aca>"
  postgres_subnet_id           = "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<postgres>"
  postgres_private_dns_zone_id = "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/privateDnsZones/butterfly.private.postgres.database.azure.com"
}
```

A runnable configuration is in
[`examples/existing-network`](examples/existing-network).

### What the network owner provides

- **`aca` subnet**: /27 or larger (a /23 leaves room to grow), delegated to
  `Microsoft.App/environments`, used by nothing else.
- **`postgres` subnet** (module's database only): delegated to
  `Microsoft.DBforPostgreSQL/flexibleServers`, used by nothing else. The
  Flexible Server adds a `Microsoft.Storage` service endpoint to it on
  creation; if the owner manages the subnet as code, declare it there so the
  owner's next apply does not remove it.
- **Private DNS zone** (module's database only):
  `<anything>.postgres.database.azure.com`, already linked to the VNet. The
  Flexible Server writes its own A record into it.
- **`sandboxes` subnet** (only with `butterfly_config.environments`,
  [Environments](#environments)): delegated to `Microsoft.App/environments`
  like the `aca` subnet, and used by nothing else, the environment
  included. A /23 is a safe size. The workers in it need the same egress as
  the `aca` subnet, below, and the database's private FQDN must resolve
  from it.
- **Egress** from the `aca` subnet, through whatever routing the network
  has (a firewall, a NAT gateway of the owner's): to the database on 5432,
  to the container registry, Key Vault, Microsoft Entra ID and Azure Monitor,
  to the Container Apps platform endpoints listed in Microsoft's
  documentation ("Securing a virtual network in Azure Container Apps"), and
  to the warehouses Butterfly connects to. `egress_ip` is null in this mode:
  ask the owner which address the warehouses see.
- **NSGs** on the subnets, if any, must allow the traffic the Container Apps
  documentation lists for an environment in a custom VNet.
- **DNS**: if the VNet uses custom DNS servers, they forward what they do
  not resolve to Azure DNS (`168.63.129.16`); otherwise the apps cannot
  resolve the database's private FQDN.
- **Load balancer** (internal environment): an Application Gateway, or
  Front Door with Private Link, that forwards to `internal_ingress.backend`:
  https to the environment's private IP on 443, with the original Host
  header (`butterfly_config.hostname`) and SNI, health probe on
  `/livez`. Before the custom domain is bound, the server's platform FQDN
  (`<name>-server.<default_domain>`, the host in `server_url`) works as Host
  too: the environment serves a publicly trusted certificate for it, so an
  Application Gateway needs no custom root. A new Application Gateway v2
  needs its own subnet delegated to `Microsoft.Network/applicationGateways`.
  Clients inside the VNet that use the platform FQDNs (`server_url`) also
  need the private zone from `internal_ingress.private_dns`.

### Permissions in the owner's subscription

The identity running Terraform needs no write access to the network:

- `Microsoft.Network/virtualNetworks/subnets/join/action` on the `aca` and
  `postgres` subnets (and the `sandboxes` subnet with
  `butterfly_config.environments`), for example a custom role holding only
  that action.
- With the module's database, `Private DNS Zone Contributor` on the zone,
  because the Flexible Server registers its record there.

### TLS and the hostname

An internal environment cannot get a platform-managed certificate, so
`custom_domain_config.certificate.source` must be `"imported"` (validated).
Upload the hostname's certificate (`commands.certificate_upload`) and bind
it in phase 3. The hostname's public record points at the load balancer,
and the `asuid` TXT record from `dns_records` must exist so the platform
accepts the binding. The load balancer terminates TLS for clients and opens
a new TLS connection to the environment, which serves the same certificate.

## Bring your own database

`database_config.create = false` uses an existing PostgreSQL database
instead of the module's Flexible Server. The module then creates no server,
no `postgres` subnet and no DNS zone, and ignores the rest of
`database_config`. Key Vault gets a `db-url` placeholder. Set it before the
first migrate run, then start the job:

```sh
$(terraform output -json commands | jq -r .set_database_url)   # fill in the <...> first
```

The placeholder is a write-only argument: Terraform writes it once and
never stores the secret's value, not even the one it reads back on refresh,
so the database password stays out of state. After changing it, restart the revisions (Key Vault references
resolve at replica start). The database must give Butterfly what the
module would otherwise set up:

- PostgreSQL 15 or newer, a database owned by Butterfly's user.
- **Direct connections** on 5432, with no PgBouncer or other
  transaction-mode pooler in between. DBOS needs session-scoped
  connections.
- TLS: `sslmode=require` (or stricter) in the URL.
- `max_connections` of at least 400, more with several server instances
  ([Scaling](#scaling)).
- The `uuid-ossp` extension available (on Azure Flexible Server, listed in
  `azure.extensions`). DBOS's migration creates it.
- `idle_in_transaction_session_timeout` of 0.
- Reachable from the `aca` subnet.

Backups, high availability and upgrades of that database are its owner's.
The encryption key (`db-encryption-key`) is still generated and guarded
here. Keep it with the database's backups.

## Inputs

| Name | Description | Default |
|---|---|---|
| `location` | Azure region | **required** |
| `registry_config` | `login_server`, `repository`, `tag`; optional `acr_id` (module grants AcrPull), `pull_with_identity` | **required** |
| `butterfly_config` | `hostname` (**required**), `create_services`, `environment`, `log_level`, `forwarded_allow_ips`, `extra_env_vars`, `sudo`; `server` (size, `instances`, `web_workers`, `workload_profile`); `workers` (a map of worker classes: `queues`, `instances`, size, `liveness_port`, `workload_profile`, `termination_grace_period_seconds`, `burst` (`max_jobs`, `linger_seconds`)); `environments` (null = off: `max_hosts`, `cpu`, `linger_seconds`; [Environments](#environments)); `migrate` (size). See [Scaling](#scaling) | — |
| `name` | Prefix for all resource names (≤ 14 chars) | `"butterfly"` |
| `resource_group` | `create` (default true) and `name` (default `<name>-rg`) | `{}` |
| `tags` | Tags on every resource | `{}` |
| `network_config` | `create` (default true): VNet / subnet CIDRs, NAT gateway on/off; `create = false`: `aca_subnet_id`, `postgres_subnet_id`, `postgres_private_dns_zone_id` of an existing network. With `butterfly_config.environments`: `sandbox_subnet_cidr`, or `sandbox_subnet_id` in an existing network. `internal` (default `!create`): internal environment behind your load balancer. See [Existing network](#existing-network) | `10.62.0.0/16`, created |
| `database_config` | `create` (default true; false = [your own database](#bring-your-own-database)); Flexible Server version, SKU, storage, backups, zone, HA, parameters (`max_connections` ≥ 400) | PG 17, `B_Standard_B2ms`, 128 GiB |
| `workload_profiles` | Environment workload profiles (Consumption is mandatory) | Consumption only |
| `custom_domain_config` | `enabled`, `domain_control_validation`, `certificate` (`managed` / `imported`) | disabled |
| `key_vault_config` | soft-delete retention, purge protection | 7 days, off |
| `log_config` | Log Analytics retention | 30 days |
| `otel_config` | OTLP export: `collector` (the module runs one that sends to Azure Monitor; `metrics_readers` get PromQL access) or `endpoint` (your own), null = off; `headers_secret`, `resource_attributes`, any other `OTEL_*` in `env`. See [Logs and telemetry](#logs-and-telemetry) | off |

Every object's fields and defaults are documented in [`variables.tf`](variables.tf).

## Logs and telemetry

Butterfly writes every log record to stdout as one JSON object per line:
`timestamp`, `severity_text`, `severity_number`, `severity`, `level`, `body`,
`logger`, `trace_id` / `span_id`, `attributes` and `resource`. The environment sends
stdout through Azure Monitor (`logs_destination = "azure-monitor"` and a
diagnostic setting) to the module's **Log Analytics** workspace (retention in
`log_config`), so logs work with no configuration. Each line is the `Log`
column of `ContainerAppConsoleLogs`; apps are `ContainerAppName`, jobs
`JobName`. The platform's own events (image pulls, probes, secret sync, the
burst jobs' scaler) are in `ContainerAppSystemLogs`. Expect a few minutes'
ingestion delay.

```kusto
ContainerAppConsoleLogs
| extend r = parse_json(Log)
| where toint(r.severity_number) >= 17
| project TimeGenerated, app = coalesce(ContainerAppName, JobName), severity = tostring(r.severity_text), body = tostring(r.body)
```

OpenTelemetry export (logs, metrics and traces over OTLP) is **off** until
you choose where it goes, one of two ways.

**Azure Monitor, through the module's collector** (`otel_config.collector`).
The module runs one OpenTelemetry Collector (`<name>-otel`, otelcol-contrib,
internal ingress, 0.5 vCPU) and points every role at it. The collector sends
to Azure Monitor's own OTLP ingestion, authenticated as the module's managed
identity, so there is no key to manage:

| Signal | Lands in |
|---|---|
| Logs | `OTelLogs` in the module's Log Analytics workspace: typed `SeverityText`, `Body`, `TraceId`, `Attributes`, `ResourceAttributes` |
| Traces | `OTelSpans` in the same workspace |
| Metrics | an Azure Monitor workspace (`<name>-amw`, managed Prometheus) the module creates; PromQL |

```hcl
otel_config = {
  collector = {} # otel/opentelemetry-collector-contrib:0.161.0, 0.5 vCPU / 1 GiB
}
```

It adds the Azure Monitor workspace, a data collection endpoint and rule
(the rule through the `azapi` provider: azurerm cannot express its OTLP
sources), `Monitoring Metrics Publisher` for the identity on the rule and
`Monitoring Data Reader` on the workspace for whoever runs Terraform. The
subscription needs the `Microsoft.Insights` and `Microsoft.Monitor`
resource providers. To pull the collector from your own registry, mirror the
image and set `collector.image` to `<login_server>/…`; it is then pulled with
the identity.

Querying the metrics takes `Monitoring Data Reader` on the workspace, a data
role that neither Reader nor Owner on the subscription carries. Name the
other people who need it, a team's group for instance, in
`collector.metrics_readers`, keyed by a name you choose:

```hcl
otel_config = {
  collector = {
    metrics_readers = {
      engineers = { principal_id = "<entra-object-id>", principal_type = "Group" } # User | Group | ServicePrincipal
    }
  }
}
```

Each entry is one role assignment,
`azurerm_role_assignment.metrics_reader["<key>"]`; adding or removing an
entry leaves the others alone. A principal may appear once, and not the
identity running Terraform, which has the role already. To bring an assignment made by hand under
Terraform, import it at that address.

```kusto
OTelLogs
| where SeverityNumber >= 13
| project TimeGenerated, role = tostring(ResourceAttributes["datafold.role"]), ServiceInstanceId, SeverityText, Body
```

Metric names keep their OTel dots, so PromQL quotes them; resource
attributes (`datafold.deployment`, `datafold.role`, `service.instance.id`, …)
are labels. The burst pools, for instance:

```promql
{"datafold.dbos.pool.target", pool="diffs"}       # bursts the controller wants
{"datafold.dbos.pool.live", pool="diffs"}         # bursts running
{"datafold.dbos.queue.enqueued", queue="storage"} # backlog
```

`commands.prometheus_query` runs one with `curl` against
`telemetry.prometheus_query_endpoint`; Azure Managed Grafana reads the same
workspace. The app exports metrics every 60 s. One worker at a time reports
the queue gauges (whichever holds the engine-metrics lock); when it stops, a
rolled-out floor for instance, its last value stays visible for PromQL's
5-minute lookback next to the new reporter's series, so read them per
`service.instance.id` rather than `max()` across them.

**Your own collector or backend** (`otel_config.endpoint`). Point it at an
OpenTelemetry Collector or OTLP backend you run, reachable from the module's
network (inside it, peered, or public over https). The app pushes logs,
metrics and traces over OTLP (http/protobuf by default) and has no
`/metrics` endpoint; for Prometheus, let the collector expose or remote-write
the metrics.

```hcl
otel_config = {
  endpoint       = "http://otel-collector.internal:4318"
  headers_secret = false # true: a secret for OTEL_EXPORTER_OTLP_HEADERS (vendor ingestion keys)
  env = {
    OTEL_TRACES_SAMPLER     = "parentbased_traceidratio"
    OTEL_TRACES_SAMPLER_ARG = "0.1"
  }
}
```

Either way:

- **Resource attributes.** The app reports only process facts (`service.name`
  = `datafold-butterfly`, `service.instance.id`, `datafold.role`, …) and
  leaves the deployment's attributes to a collector. The module sets
  `deployment.environment.name` (`butterfly_config.environment`) and
  `datafold.deployment` (`name`) through `OTEL_RESOURCE_ATTRIBUTES`. Extend
  or override them with `otel_config.resource_attributes`. They also appear
  in the `resource` field of every stdout line.
- **Duplicate logs.** By default logs go to stdout *and* OTLP, so they are in
  both `ContainerAppConsoleLogs` and the OTLP destination. Once the OTLP side
  is what you read, `env = { OTEL_LOGS_EXPORTER = "otlp" }` stops the stdout
  copy, after which the console table shows only output that bypasses the
  logger, such as interpreter crashes.
- **Credentials.** With `endpoint` and `headers_secret = true`, set the
  `key=value,key=value` string with `commands.set_otel_headers`, then roll
  the services. Never put keys in `env` or `extra_env_vars`; those are plain
  configuration.
- **Off switch.** `env = { OTEL_SDK_DISABLED = "true" }` stops all export
  whatever the endpoint. stdout logging is unaffected.
- **`butterfly_config.environment` is not telemetry.** `DATAFOLD_ENV` gates app
  behaviour: `prod` (the default) stops the installation host from being
  changed through the settings API and ignores the feature-adjustment request
  header. `dev` exposes internal API routes and development hooks. Use `prod`
  for anything real.

## Availability

The default is a **single-zone** deployment: the Flexible Server runs
without high availability (one server, `zone` picked by Azure unless set)
and the Container Apps environment is not zone-redundant. A zone outage
makes Butterfly unavailable until the zone recovers. For a standby, set
`database_config.high_availability` (`ZoneRedundant` needs a General
Purpose or Memory Optimized SKU; see [`examples/complete`](examples/complete)).

## Scaling

The server and the floor workers run fixed counts that Terraform owns. A
worker class can add a **burst pool**: run-to-completion workers that
Container Apps starts on what the pool controller reports, and that end on
their own.

All of this needs a Butterfly build from 2026-10-09 or later: worker pools
(`DATAFOLD_WORKER_ROLE`, `DATAFOLD_WORKER_POOL`, the pool controller) and a
unique executor id per process. Running more than one worker process (two
classes, `instances > 1`, or any burst) relies on that build's executor
lease: every worker holds a Postgres lease on its id, and the in-flight work
of a worker that stops is re-enqueued by the others about a minute after its
lease is gone.

### The server: a fixed count

`server.instances` (default 1) is the server app's minimum and maximum
replica count: Terraform owns it, and changing it is an apply. The app has no
scale rule of its own; Container Apps then applies its default HTTP rule,
which `min = max` leaves nothing to do. `commands.server_replicas` lists what
runs now.

Every instance can open up to ~210 database connections (a pool of 10 with
an overflow of 200 per process). Size `database_config.max_connections`
(floor 400) and the SKU for the instances plus every worker that can run
(see [Cost](#cost)).

### Workers: classes and floor workers

`butterfly_config.workers` is a map of **worker classes**. The class name is
the workers' `DATAFOLD_WORKER_POOL`. Each class serves its own queues
(`DATAFOLD_DBOS_QUEUES`, with an optional `:slots` concurrency per queue) at
its own size and workload profile.

A class runs `instances` (default 1) **floor workers**
(`DATAFOLD_WORKER_ROLE = floor`): one container app,
`<name>-worker-<class>` (at most 32 characters, validated), at a fixed
replica count (min = max), with no ingress and no scale rule. A floor worker
fires every scheduled cron, never exits on its own, and is probed on its
`GET /livez` (port 8091: "a cron fired in the last five minutes"). On a
deploy, Container Apps starts the new revision's replicas beside the old
ones and then stops the old ones, so the queues are never unserved; the
overlap is safe because every process has its own executor id. No worker
pins `DATAFOLD_EXECUTOR_ID`.

The old replicas are **not drained**. Observed three times (a template
change and a revision restart): the platform logs the old container as
`ManuallyStopped` about 30 s after the new one starts, but the worker never
sees a SIGTERM (it logs nothing, never stops dequeuing) and is killed when
the 120 s `termination_grace_period_seconds` runs out. A SIGTERM delivered
to the worker drains it as designed. So on every rollout the old floor
keeps taking work for about 2.5 minutes, and what it was running is
recovered on the new floor through the executor lease: nothing is lost, but
a long step starts over. Roll floors when they are quiet if that matters.
Microsoft acknowledges that the Consumption profile delivers signals
differently from dedicated profiles
([azure-container-apps#1493](https://github.com/microsoft/azure-container-apps/issues/1493));
a dedicated profile for the floor classes is their mitigation, not yet
verified with this module.

**The default classes.** Without `workers`, the module runs three classes,
split by what their work consumes, so a diff that runs out of memory stops
only a `diffs` worker. Each is one floor worker at Consumption's largest
size, 4 vCPU / 8 GiB:

| Class | Queues | What the size means |
|---|---|---|
| `scheduler` | `io`, `orchestration`, `monitors`, `compute`, `highmem` | Crons, short work and the parents that mostly wait peaked under 1 GiB in production. The rest is for KG builds (`highmem`). |
| `diffs` | `storage`, `storagehigh`, `warehouse` | A diff sizes itself to its slot's share: 8 GiB less a 20 % reserve, over two `storage` slots and one `storagehigh` slot, is ~2 GiB a diff, and a replica has about 12 GiB of scratch. For larger diffs, put this class on a dedicated profile, as [`examples/complete`](examples/complete) does (16 GiB, ~4 GiB a diff). |
| `thunderbolt` | `thunderbolt`, `ci` | Eight agent runs at once, each an LLM conversation, a repo clone and a sandbox. |

Setting `workers` replaces the whole map, so write out every class you
want, as [`examples/complete`](examples/complete) does.

**Keep diffs in a class of their own.** A diff sizes its memory from the
class's diff slots (`storage` and `storagehigh`) and treats the rest of the
replica as its own. In a class that also serves `thunderbolt`, `compute` or
`highmem`, a large diff takes the memory that work needs, and an
out-of-memory kill stops both.

One class with `queues = null` (`workers = { all = {} }`) serves every queue
a stock worker can: the cheapest layout, with no isolation between diffs and
the rest. With more than one class every class lists its queues, the lists
are disjoint (validated), and together they must cover every queue the app
enqueues onto: a queue nobody serves waits for ever. The default classes
cover every stock queue.

#### The scheduler class

Exactly one class serves `io`: the single class with `queues = null`, or the
one class whose `queues` names `io`. That class also serves `orchestration`
(orchestration parents dispatch their children onto `io`), runs at least one
floor worker, and has no `burst`: only floor workers fire the scheduled crons
and run their firings. All of this is validated. The default also gives the
scheduler KG builds (`compute`, `highmem`); if those grow, move them to a
class of their own.

### Bursts

`burst = { max_jobs = N }` on a class gives it a burst pool. Burst workers
(`DATAFOLD_WORKER_ROLE = burst`) serve the class's queues, take no scheduled
work, and exit 0 once the pool controller has marked them draining and they
have finished, or once they have had nothing to do for `linger_seconds`.
Nothing the platform does on its own stops a running one. A class may run
floor workers and bursts on the same queues (the controller counts the
floors), or `instances = 0` and bursts only. A bursting class must name its
queues and must not serve `io` or `orchestration` (validated).

The first bursting class adds the **pool controller**, `<name>-controller`:
one fixed replica running `dbos_controller` on Consumption (0.5 vCPU,
1 GiB), with an internal-only ingress on port 8092 and liveness and
readiness probes on its `GET /livez`. It reads the queues and the live
workers from the database every 15 s, and answers `GET /pools/<class>` with
`{"pool", "jobs", "target", "live", "draining"}`. `DATAFOLD_BURST_POOLS`
tells it which classes burst on which queues (`class=queues;…`, in key
order). A second replica, which exists briefly while a new revision rolls
out, waits for the controller's database lock and answers the same numbers.

Each bursting class gets one event-driven **Container Apps job**,
`<name>-burst-<class>`. One execution is one burst worker, at the class's
size, with the same scratch volumes, identity, registry and secrets as a
floor worker, and no probes (a burst fires no crons, so `/livez` would fail
and kill running work).

#### The burst path

```
  the class's queues in Postgres (running + queued workflows)
                │ read every 15 s
                ▼
  ┌──────────────────────────────────────┐    marks the surplus `draining`
  │ <name>-controller   (1 replica)      ├───────────────────────────────┐
  │ GET /pools/<class> :8092 → {"jobs"}  │                               │
  └──────────────────▲───────────────────┘                               │
                     │ GET https://<name>-controller.internal.           │
                     │     <environment default domain>/pools/<class>    │
                     │ every 15 s, internal ingress (TLS)                │
  ┌──────────────────┴───────────────────┐                               │
  │ <name>-burst-<class>  (job)          │                               │
  │ event trigger, rule type metrics-api │                               │
  │   valueLocation = jobs               │                               │
  │   targetValue   = 1                  │                               │
  │   0 … max_jobs executions            │                               │
  └──────────────────┬───────────────────┘                               │
                     │ starts executions up to `jobs`                    │
                     ▼                                                   │
  ┌──────────────────────────────────────┐  `draining` (a database row)  │
  │ burst worker                         │◄──────────────────────────────┘
  │ DATAFOLD_WORKER_ROLE = burst         │
  └──────────────────┬───────────────────┘
                     │ drained, or idle for linger_seconds (+ jitter)
                     ▼
                  exit 0
```

- **How many.** Per queue the controller needs
  `ceil((running + queued) / slots) − live floor workers serving it`
  bursts, takes the largest over the class's queues, and never less than the
  bursts still busy. `jobs` is that target plus the bursts still draining,
  because the platform counts a running execution whether it drains or not.
  `targetValue = 1` makes `jobs` the number of executions as is; the job
  starts executions until that many run, up to `max_jobs`.
- **Scale-in** happens only in the database. When a pool has had more live
  bursts than it needs for two minutes, the controller marks the least busy
  ones `draining`; they stop taking work, finish what they run and exit 0. A
  burst that idles past `linger_seconds` (plus up to 20 % jitter) exits too.
- **Unknown pool or no tick yet** → the controller answers 503 and the job
  starts nothing new.
- **Failures.** A burst exits 0 only after a clean drain. Anything else is a
  failure: the job retries it with a fresh replica (`replica_retry_limit =
  2`), and the executor lease recovers its unfinished work.
- **Deploys.** A new image changes the job's template; executions start from
  the new image from then on. New work is stamped with the new build, so
  the controller drains an idle burst of an older build at once, and a busy
  one finishes first. An old burst can therefore run for hours against a
  schema the new build migrated: migrations must stay backward compatible
  for one build (expand, then contract).

The scale rule's URL is the controller's internal FQDN, built from the
environment's `default_domain`: the form Microsoft documents for calls to an
internal ingress from inside the environment. The short form
`http://<name>-controller` would need plain HTTP on the ingress, which this
module never allows. The rule adds no identity, role or secret: the endpoint
is reachable only from inside the environment, needs no credentials, and
answers with pool names and counts, never customer data.
`outputs.worker_classes.<class>.burst.pool_url` is the URL in use.

#### Knobs

| Field | What it does |
|---|---|
| `queues` | The class's queues and slots (`storage:2,warehouse:4`). For a burst, the slots per queue are what one burst runs at once and the divisor of the controller's target |
| `instances` | Floor workers, fixed. 0 only with `burst` |
| `cpu`, `memory`, `workload_profile` | The size of every worker of the class, floor and burst. On Consumption cpu:memory is 1:2, at most 4 vCPU / 8 GiB |
| `termination_grace_period_seconds` | Floor workers only (Container Apps jobs have no such setting) |
| `burst.max_jobs` | The most burst workers at once: the job's maximum executions |
| `burst.linger_seconds` | How long an idle burst waits for work before it exits (default 300, plus up to 20 % jitter) |

Fixed by the module: polling every 15 s, one replica per execution, no
minimum executions, two retries, and the longest replica timeout the
platform accepts. Microsoft documents no maximum for it, the API types it as
a 32-bit integer and the provider checks only that it is at least 1, so the
module sets 2,147,483,647 s (about 68 years): a diff can run for many hours,
and a timeout would kill it mid-run.

#### Cost

- A burst is billed only while its execution runs: on Consumption per
  vCPU-second and GiB-second, including up to `linger_seconds` (+20 %) of
  idling after its last work. `max_jobs` × the class's size is the ceiling.
- The controller is always on: 0.5 vCPU and 1 GiB on Consumption.
- On a dedicated workload profile, bursts take room on its nodes, and nodes
  are billed while up: its `maximum_count` must leave room for `max_jobs`
  executions.
- Every worker opens its own database connections (a pool of 10 + overflow,
  plus DBOS's own small pool and the lease), and so does the controller.
  Count `server.instances` + every class's `instances` + every `max_jobs`
  + 1 when sizing `max_connections`.
- The ingress, the scale rule and the jobs create no other Azure resources.

#### Caveats

- **Verified live** (France Central, azurerm 4.81, a backlog of 300 and
  then 3000 short workflows on a burst-only class with `max_jobs = 2`):
  the platform's job scaler reaches the controller's internal https FQDN
  and starts executions within one polling interval (15 s); it accepts the
  2,147,483,647 s replica timeout; bursts leave with exit 0 on both paths,
  idle (`Leaving: idle for over …`) and drained by the controller
  (`Leaving: drained and running nothing`), and their executions end
  `Succeeded`; and a template change (any apply that touches the class,
  every image upgrade) updates the job in place and leaves the running
  executions alone: they finish on the old template, new ones start on the
  new one. The scaler reports `KEDAScalerFailed` until the controller first
  answers, for about 30 s after a fresh deploy; after that,
  `ContainerAppSystemLogs | where JobName == "<name>-burst-<class>" and Reason startswith "KEDA"`
  shows each decision (`KEDAScalingDecision`, `KEDAJobsCreated`).
- **Short workflows end bursts early.** A burst decides it is idle from its
  busy slots sampled every 10 s, so a queue of sub-second workflows looks
  idle and a burst leaves after `linger_seconds` while work is still queued;
  the platform then starts a fresh one (about a minute to boot). The work
  is done either way; it only costs restarts. Diffs, which run for minutes,
  are not affected.
- **Read the plan before changing a burst pool.** A job that the plan
  replaces is deleted with its running executions. Template and size changes
  update the job in place; the provider marks the trigger block force-new,
  so check that a `max_jobs` change shows as an update, not a replacement.
- **A stopped burst gets about 30 s.** Container Apps jobs have no
  termination grace setting, so a burst the platform stops (maintenance,
  node scale-down, a manual stop) has about 30 s rather than the floor's
  90 s drain. Its work comes back through the executor lease, and the retry
  starts a fresh burst.
- **Scratch space.** The EmptyDir volumes live in the replica's ephemeral
  storage, which Microsoft sizes by vCPU (8 GiB above 1 vCPU; about 12 GiB
  free was observed on a 4 vCPU Consumption replica). A diff that spills more
  fails. Scratch is per replica and gone with it: a diff recovered on
  another worker starts over.
- **The internal ingress is open inside the environment.** Any app in it can
  call the controller's `/livez` and `/pools/<class>`. They answer with pool
  names and counts, never customer data.
- **Execution history** keeps the last 100 executions per job; older ones
  are only in Log Analytics.
- **Replica counts are a target.** Container Apps may run an extra floor
  replica during platform maintenance. Unique executor ids make that safe.

### Changing the classes

Changing the map and applying is the whole procedure. Adding a class creates
its app and, with `burst`, its job (and the controller with the first
bursting class). Removing a class deletes its app and its job; a floor
worker's in-flight work is re-enqueued onto its queues, so move those queues
to another class in the same apply, or the work waits for a worker that
serves them. Renaming a class is a removal plus an addition.

The layout of [`examples/complete`](examples/complete) keeps the default
classes and their queues, gives `diffs` a dedicated node and lets
`thunderbolt` burst:

```hcl
workers = {
  scheduler   = { queues = "io,orchestration,monitors,compute,highmem", instances = 1, cpu = 4, memory = "8Gi" }
  diffs       = { queues = "storage,storagehigh,warehouse", instances = 1, cpu = 4, memory = "16Gi", workload_profile = "D4" }
  thunderbolt = { queues = "thunderbolt,ci", instances = 0, cpu = 4, memory = "8Gi", burst = { max_jobs = 2 } }
}
```

Every class pulls the same image tag, which DBOS needs (cron firings are
stamped with the newest build and only that build dequeues them).

### Environments

An agent environment is a directory and the commands an agent runs on it.
Every command runs in a **cell**: a sandbox the worker builds with
bubblewrap, which needs unprivileged user namespaces. A Container Apps app
or job refuses them (measured on the Consumption and a Dedicated profile;
no setting allows them), so without this pool a worker here logs
`cell support: ok=False` at start and every environment request is answered
`no_cell`.

`butterfly_config.environments` (null = off) gives environments a pool of
their own, whose workers run in [Container Apps
Sandboxes](https://learn.microsoft.com/azure/container-apps/sandboxes-overview):
a microVM each, with its own kernel, where a cell can be built.

```hcl
environments = { max_hosts = 1, cpu = 8 }
```

```
an agent asks for an environment
  → the app places its host on the `environments` queue   (DATAFOLD_ACTOR_ENVIRONMENT_POOL, set for every role)
  → the pool controller's GET /pools/environments says 1
  → the platform starts an execution of <name>-burst-environments
  → its container is the launcher (the Butterfly image's `sandbox_burst` command):
      a sandbox of the same image on the `sandboxes` subnet, the worker in it
      (a one-shot burst: one host, then it exits)
  → the launcher prints the worker's output, and when the worker exits it
    deletes the sandbox and ends with the worker's exit code
```

It needs a Butterfly build whose image entrypoint has the `sandbox_burst`
command. With an older build the job fails at start and environment
requests wait for a worker that never comes: turn the pool on only once
that build runs. No published build has the launcher without the command:
both arrived together.

A sandbox must boot the build its job runs. The job's image moves without
Terraform when images are promoted by tag
([`examples/image-sync`](examples/image-sync)), so `registry_config.tag` may
name an older build than the one running. The launcher therefore pulls
`<repository>:<its own build's version>`, the tag a sync writes for every
build, and where the registry has no such tag it pulls
`<repository>:<registry_config.tag>`. If you push images under tags of your
own and move them, keep the tag and the job in step, or push the version
tag too.

Sandbox groups are a stable resource type, but the API the launcher calls to
create and follow a sandbox is still a preview version
(`2026-09-01-preview`): expect it to change.

What the module adds, in `sandbox.tf` and `network.tf`:

- The **`sandboxes` subnet**, delegated to `Microsoft.App/environments` and
  behind the NAT gateway, so a sandboxed worker leaves from
  `outputs.egress_ip` like every other role and reaches the database at its
  private address. `network_config.sandbox_subnet_cidr` defaults to
  `10.62.4.0/23`, which fits the default VNet: with CIDRs of your own, set
  it to a free range (the plan refuses one outside the VNet or over another
  subnet). With an [existing network](#existing-network) pass
  `network_config.sandbox_subnet_id`: a subnet with that delegation, used by
  nothing else (a /23 is a safe size), in a VNet that resolves and reaches
  the database.
- A **sandbox group** `<name>-sandboxes`, this deployment's alone, and its
  **VNet connection** to that subnet. A sandbox itself is made through the
  group's API by the launcher: Terraform never creates or sees one.
- **Two identities, kept apart.** The deployment's identity holds `Container
  Apps SandboxGroup Data Owner` on the group: the launcher runs as it, and
  nothing else holds that role. The sandbox's own identity,
  `<name>-sandbox-id`, is the only one the group carries, so it is the only
  one code in a sandbox can use. It may read the worker's secrets, each
  through a role on that one secret, and pull the image for a sandbox's disk
  (`AcrPull`, granted with `registry_config.acr_id`; otherwise grant it to
  `outputs.environments.sandbox_identity.principal_id`).
- The job **`<name>-burst-environments`** (0.25 vCPU, no scratch volume: the
  files are in the sandbox), and the **pool controller** if no class
  bursts yet.

#### Knobs

| Field | Default | What it does |
|---|---|---|
| `max_hosts` | 1 | The most hosts, and so sandboxes, at once. The app runs one host per organisation and build, so one is right for a deployment with one organisation. The job's own maximum is four times this: a deploy leaves the old build's host draining beside the new one |
| `cpu` | 8 | A sandbox's vCPUs: 0.25, 0.5, 1, 2, 4, 8 or 16. Memory is 2 GiB and disk 20 GiB per vCPU, the most the platform gives, so 8 is 16 GiB and 160 GiB: the memory the app gives this worker on Kubernetes (2 vCPU, 16 GiB, 200 GiB, sized for about ten loaded 5 GB environments). Every environment of the organisation loaded at once shares them. 4 halves the cost and the room |
| `linger_seconds` | 300 | How long a host's worker that found no work waits before it exits |

#### What to know

- **A host lives while one of its environments is loaded:** a day past the
  last request. Its sandbox bills per second while it runs (vCPU and memory
  at the Consumption rates; the default size is about twice a default
  worker's) and the launcher beside it is a 0.25 vCPU execution. Nothing
  runs while no environment is loaded.
- **The first host after a new image** waits for the sandbox disk image to
  be built from it, about a minute, once per build.
- **Disk images are kept.** The group holds one per build that ran a host;
  the launcher does not delete older ones yet. They are stored, not run.
- **An environment's files** are on the sandbox's own disk and are saved to
  the database when the environment unloads, as on every platform. A host
  that ends without an unload (the sandbox is lost) brings each environment
  back from its last save.
- **Outbound TLS.** By default a sandbox's outbound HTTPS is re-signed by
  the platform's egress proxy. The launcher creates every sandbox with the
  egress policy "allow, no traffic inspection", so the worker sees each
  server's own certificate.
- **Secrets never pass through the sandbox API.** The launcher's job holds
  none. It gives the sandbox the worker's plain variables and the names of
  the secrets it needs: the database URL and the encryption key, and the
  OTLP headers where your own endpoint has secret ones. The worker reads
  them from Key Vault as the sandbox's identity, which can read those and no
  other. The install password and the admin panel's OAuth client stay with
  the server.
- **Who can look into a sandbox.** Whoever holds `Container Apps
  SandboxGroup Data Owner` on the group can run commands in its sandboxes.
  The module gives it to the deployment's identity only. Give it to no
  person's account; a test that does removes it afterwards.
- **Isolation** is the worker's cell, as on Kubernetes: the worker and the
  agent's commands share one microVM, with bubblewrap between them. The
  microVM is what separates a host from everything else.
- **Logs** of a sandboxed worker are the launcher's output: the job's
  console log (`ContainerAppConsoleLogs`, container `launcher`).
- **Stopping an execution** does not cut the host. This is the launcher's
  behaviour, not the module's: it passes the stop to the worker, which saves
  its environments in the sandbox whether the launcher still runs or not,
  and a sandbox whose launcher is gone suspends after 25 minutes without it
  (1500 s: above the worker's 600 s to drain plus 600 s to save, so a drain
  finishes first) and is then deleted.
- **Quota.** Sandboxes have a vCPU quota per subscription and region of
  their own; check it against `max_hosts × cpu`.
- **No OTLP from a sandboxed worker with `otel_config.collector`.** The
  collector's address is internal to the environment and does not answer
  from the `sandboxes` subnet, so the module leaves
  `OTEL_EXPORTER_OTLP_ENDPOINT` out of the sandboxed worker's variables: it
  exports no metrics and no OTLP logs. Its log lines still reach the job's
  console log through the launcher. An endpoint of your own
  (`otel_config.endpoint`) is passed on as it is.

#### Beside Kubernetes

The app's own Kubernetes deployment runs the same pool as a burst pod
(`deploy/k8s/components/environment-pool` in the app's repository). What an
agent and its owner see is meant to be the same here; this is where the two
stand.

| | Kubernetes | Here | |
|---|---|---|---|
| Who runs an environment | a one-shot burst worker per host, one host per organisation and build | the same worker, the same settings | same |
| What starts it | KEDA `ScaledJob` on the pool controller's `GET /pools/environments` | an event-driven job on the same endpoint, whose container (the launcher) starts the worker in a sandbox | equivalent |
| Cap | the controller's cap; the scaler allows four times it | `max_hosts`; `max_executions = 4 × max_hosts` | same |
| A command's isolation | a bubblewrap cell built by the worker | the same cell, the same code | same |
| The worker's isolation | a pod, with the runtime's seccomp profile off so a cell can be built | a microVM with its own kernel; nothing to turn off | equivalent, a stronger outer boundary |
| Size | 2 vCPU, 16 GiB, 200 GiB of scratch | 8 vCPU, 16 GiB, 160 GiB by default: memory matched, since the platform ties memory and disk to vCPUs (16 vCPU would give 320 GiB) | equivalent: 40 GiB less disk, more CPU |
| Scratch | a `/data` volume, gone with the pod | the sandbox's own disk (the worker's `/tmp` fallback), gone with the sandbox | equivalent |
| Start | the scaler's poll, then a pod (a node first, if none has room) | the poll, then the job's replica and the sandbox: about a minute measured; one more for the first host of a new build, while its disk image is built | equivalent |
| Outbound | the cluster's egress | the NAT gateway, `outputs.egress_ip`, like every other role; TLS inspection off | same address as the rest of the deployment |
| Save and restore | at an unload, to the database or the organisation's bucket; a new host restores | the same; measured across two sandboxes | same |
| A stop | SIGTERM, 660 s for running commands and saves, inside a 780 s grace | the launcher passes the stop on; the worker has the same 660 s in the sandbox, whether the launcher lives or not | equivalent; not yet measured with large environments |
| A deploy | the old build's burst drains, the new build's takes over | the same, plus the new build's disk image. Measured with six environments loaded: the old host saved and moved them in under 1 s, and the launcher deleted its sandbox. The next request's cold start on the new build took about 2 minutes, including about 45 s for the disk image, then the environment restored | same |
| Environment images from a Dockerfile | built by the worker in a cell, on its disk, rebuilt by the next host | the same code in the sandbox: run and passed. The app's real-build and image-cell tests passed in a sandbox, and on a deployment an environment built from a Dockerfile (a base image, a `pip install`, a user) answered its commands | same |
| Memory environments | one cell per view over one directory | the same code in the sandbox: run and passed. The app's view tests passed in a sandbox, and on a deployment a memory environment wrote its own part and found `/org` read-only | same |
| Logs | the pod's log | the launcher prints the worker's lines: the job's console log | equivalent |
| Metrics and OTLP | the deployment's exporter | none from a sandboxed worker with `otel_config.collector` (above) | **gap** |
| Cells for other work (quality gates, custom tools and scripts of an agent run, under the app's `thunderbolt_cells` flag) | on any worker whose pod allows a cell | not ported, by decision: agent environments take their place. Those runs are on the worker classes, which are Container Apps apps and cannot build a cell. Leave the flag off | **not ported**, by decision |
| Old disk images | none | one per build is kept in the group; the launcher does not delete them yet | **gap**, small |

`terraform output environments` has the job, the group and three commands:

```sh
# .commands.executions: hosts now and recently
az containerapp job execution list -n <name>-burst-environments -g <resource-group> --subscription <subscription> -o table
# .commands.logs: the latest host's worker, through its launcher
az containerapp job logs show -n <name>-burst-environments -g <resource-group> --subscription <subscription> --container launcher
# .commands.pool: the number the scale rule reads
az containerapp exec -n <name>-controller -g <resource-group> --subscription <subscription> \
  --command 'curl -s http://127.0.0.1:8092/pools/environments'
```

## Upgrading from v0.1

v0.1 ran one worker (`butterfly_config.worker`) with a pinned executor id,
and the server scaled between `min_replicas` and `max_replicas`. Move the
settings by hand:

| v0.1 | Now |
|---|---|
| `server.min_replicas`, `server.max_replicas` | `server.instances` (fixed) |
| `worker = { … }` | `workers`: three classes by default ([Scaling](#scaling)) |
| `worker.executor_id` | gone: every worker takes a unique id |
| `commands.worker_logs` | `worker_commands.<class>.logs` |
| Logs in `ContainerAppConsoleLogs_CL` / `ContainerAppSystemLogs_CL` (`Log_s`, `ContainerAppName_s`) | `ContainerAppConsoleLogs` / `ContainerAppSystemLogs` (`Log`, `ContainerAppName`, `JobName`) through a diagnostic setting; the environment is updated in place, and older rows stay in the `_CL` tables until their retention ends. Update saved queries and alerts |

Terraform drops object attributes it does not know without an error, so a
leftover `worker = { … }` or `min_replicas` is ignored silently. The v0.1
worker becomes the `scheduler` class: its app's name changes from
`<name>-worker` to `<name>-worker-scheduler`, so the apply replaces it and
adds the `diffs` and `thunderbolt` apps. The new workers recover the old
one's pending work through the executor lease. Upgrade the image to a
build from 2026-10-09 or later first.

## Outputs

| Name | Description |
|---|---|
| `server_url`, `server_fqdn` | Platform URL/FQDN of the server (after phase 2) |
| `url` | `https://<hostname>` |
| `dns_records` | TXT and CNAME to create for the custom domain |
| `egress_ip` | Static outbound IP — add it to database/warehouse allow-lists. Null without the module's NAT gateway |
| `internal_ingress` | With an internal environment: `backend` (`ip_address`, `port`, `protocol`, `host`, `probe_path`) for your load balancer and `private_dns` (`zone`, `records`) for the platform FQDNs; null otherwise |
| `identity` | User-assigned identity (`id`, `principal_id`, `client_id`) |
| `commands` | Ready-to-run Azure CLI commands, each with `--subscription` (migrate, `running_image`, server logs / shell / restart / replicas, `controller_logs` / `controller_restart` with a burst pool, `collector_logs` / `prometheus_query` with `otel_config.collector`, install password, image import, certificate upload, `set_database_url` with `database_config.create = false`) |
| `telemetry` | With `otel_config.collector`: `collector_name`, `otlp_endpoint`, `monitor_workspace_id`, `prometheus_query_endpoint`, `data_collection_rule_id`; null otherwise |
| `environments` | The environments pool: `job_name`, `pool_url`, `max_hosts`, `sandbox_group` (`name`, `id`), `sandbox_identity` (`id`, `principal_id`, `client_id`), `subnet_id`, a sandbox's `cpu`, `memory_gb`, `disk_gb`, and `commands` (`executions`, `logs`, `pool`); null without `butterfly_config.environments` |
| `worker_classes` | Every class's floor app `name` (null at `instances = 0`), `queues`, `instances`, size, workload profile, and `burst` (null, or `max_jobs`, `linger_seconds`, `job_name`, `pool_url`) |
| `controller` | The pool controller's `name` and `burst_pools`; null when no class bursts and there is no environments pool |
| `worker_commands` | Per worker class, each with `--subscription`: `logs`, `shell`, `restart`, `replicas` with floor workers; `burst_executions`, `burst_logs`, `burst_scale`, `burst_pool` with a burst pool |
| `image` | The image of the last apply; `commands.running_image` shows what runs now ([Which build runs](#which-build-runs)) |
| `resource_group_name`, `environment`, `key_vault_name`, `postgres_fqdn`, `postgres_server_name` (null with your own database), `log_analytics_workspace_id` | Resource references |

## Operations

All commands below are also in `terraform output commands` with your names
filled in. Each one names its subscription (`--subscription`), so it never
acts on whatever subscription the Azure CLI has as its default; the outputs
fill in the deployment's. `image_import` names the registry's, from
`registry_config.acr_id`; without it, fill in `<acr-subscription>`. The
Prometheus token in `prometheus_query` is tenant-wide, so that command names
the tenant (`--tenant`) instead.

### Which build runs

`terraform output image` is the image of the last apply. When something
deploys without Terraform, [`examples/image-sync`](examples/image-sync) for
instance, the apps move on and that output is stale until the next apply. To
see what the server runs now (read-only, `commands.running_image`):

```sh
az containerapp show -n <name>-server -g <resource-group> --subscription <subscription> \
  --query 'properties.template.containers[0].image' -o tsv
```

### Import the image into ACR

```sh
az acr import --name <acr-name> --subscription <acr-subscription> \
  --source <source-registry>/<repository>:<tag> \
  --image <repository>:<tag> \
  [--username <user> --password <token>]   # when the source is private
```

**Automatic updates.** [`examples/image-sync`](examples/image-sync) does this
import on a schedule. By default, it runs every two hours. A Container Apps job
copies each new Datafold build into a registry. Then it runs the migration and
moves the apps and jobs to the new build. The Butterfly configuration reads the
build from the resource tag `butterfly-version` of the registry. For the design
and for failures, refer to [`docs/image-sync.md`](../../../docs/image-sync.md).

### Run migrations

```sh
az containerapp job start -n <name>-migrate -g <resource-group> --subscription <subscription>
az containerapp job execution list -n <name>-migrate -g <resource-group> --subscription <subscription> -o table
az containerapp job logs show -n <name>-migrate -g <resource-group> --subscription <subscription> --container migrate
```

The execution status only says failed/succeeded; the console log has the reason.

### Import a certificate

For a certificate obtained outside Azure (e.g. certbot DNS-01). PEM files
must be converted to PFX first:

```sh
openssl pkcs12 -export -out cert.pfx -inkey privkey.pem -in fullchain.pem -passout pass:<pfx-password>
az containerapp env certificate upload -g <resource-group> --subscription <subscription> -n <name>-env \
  --certificate-name <cert-name> --certificate-file cert.pfx --password <pfx-password> --query id -o tsv
```

Pass the printed id as `custom_domain_config.certificate.certificate_id` with
`source = "imported"`. The private key never enters Terraform state. To renew,
upload a new certificate, change the id, apply.

### Admin panel secrets (`sudo` on)

```sh
az keyvault secret set --vault-name <key-vault> --subscription <subscription> -n sudo-google-client-id --value <id>
az keyvault secret set --vault-name <key-vault> --subscription <subscription> -n sudo-google-client-secret --value <secret>
az containerapp revision restart -n <name>-server -g <resource-group> --subscription <subscription> \
  --revision $(az containerapp revision list -n <name>-server -g <resource-group> --subscription <subscription> --query '[0].name' -o tsv)
```

Key Vault references resolve at replica start, so any changed secret needs a
restart or a new revision — `commands.server_restart`, every class's
`worker_commands.<class>.restart` and, with a burst pool,
`commands.controller_restart`. Burst executions read them when they start.

### Logs and shell

- `az containerapp logs show -n <app> -g <resource-group> --subscription <subscription> --type console --tail 100`
  (JSON lines); `--type system` for image pulls, secret sync and probes.
  Both also land in Log Analytics (`ContainerAppConsoleLogs`,
  `ContainerAppSystemLogs`; [Logs and telemetry](#logs-and-telemetry)).
- `az containerapp exec` needs a TTY. Non-interactively:
  `script -qec "az containerapp exec -n <name>-server -g <resource-group> --subscription <subscription> --command '<cmd>'" /dev/null`.
- Worker classes: `worker_commands.<class>.logs` / `.shell` / `.restart`
  for floor workers, `.burst_logs` for the latest burst execution; after a
  restart the class's workers recover the stopped ones' pending workflows
  through the executor lease. `worker_classes` shows what runs where;
  `commands.controller_logs` is the pool controller's console.
- The image has `curl` and `python` but no `psql`.

### Workers and bursts

Per class, from `terraform output worker_commands`:

```sh
# .replicas: floor workers now
az containerapp replica list -n <name>-worker-<class> -g <resource-group> --subscription <subscription> -o table
# .burst_executions: bursts now and recently
az containerapp job execution list -n <name>-burst-<class> -g <resource-group> --subscription <subscription> -o table
# .burst_logs: the latest execution
az containerapp job logs show -n <name>-burst-<class> -g <resource-group> --subscription <subscription> --container worker
# .burst_scale: the trigger and rule
az containerapp job show -n <name>-burst-<class> -g <resource-group> --subscription <subscription> \
  --query properties.configuration.eventTriggerConfig
# .burst_pool: the number the rule reads
az containerapp exec -n <name>-controller -g <resource-group> --subscription <subscription> \
  --command 'curl -s http://127.0.0.1:8092/pools/<class>'
```

To change a class's floor count, change `instances` and apply (a new
revision, started beside the old one). To stop bursting for a while, lower
`max_jobs` and apply; running bursts finish, since nothing stops them.

### Destroying

The Flexible Server, the encryption key and its Key Vault secret carry
`prevent_destroy = true`: losing the encryption key makes every encrypted
column unreadable. `terraform destroy` therefore refuses. For a deliberate
teardown:

1. Back up `db-encryption-key` if the data matters.
2. Delete the database server outside Terraform (not with your own database):
   `az postgres flexible-server delete -g <resource-group> --subscription <subscription> -n <server> --yes`.
3. Forget the guarded resources:
   `terraform state list | grep -E 'postgresql_flexible_server|db_encryption_key' | xargs -n1 terraform state rm`.
4. `terraform destroy`.

With `butterfly_config.environments`, the sandbox group goes with its
sandboxes and disk images. Deleting the `sandboxes` subnet waits for the
group's VNet connection to release it, which can take several minutes.

Key Vault is soft-deleted on destroy. The examples set
`purge_soft_delete_on_destroy = true`, which purges it unless purge
protection is on; with purge protection the name is blocked for the
retention period (`az keyvault list-deleted --subscription <subscription>`).
The random suffix in the vault name means a new deployment does not collide with it.

## Design notes and limits

- **TLS only.** The ingress redirects :80 to :443 (`allow_insecure_connections = false`)
  and `DATAFOLD_ENFORCE_HTTPS` is hard-coded `true`. There is no plain-HTTP path.
- **Direct PostgreSQL connections.** DBOS needs session-scoped connections:
  no PgBouncer, port 5432, `sslmode=require`. `max_connections` has a floor
  of 400.
- **Fixed server, floor and burst workers.** The server runs
  `server.instances` replicas and each class `instances` floor workers. A
  class with `burst` adds an event-driven job whose executions the
  platform's KEDA starts on the pool controller's `GET /pools/<class>`; no
  worker pins `DATAFOLD_EXECUTOR_ID` ([Scaling](#scaling)).
- **Trusted proxy range.** `forwarded_allow_ips` defaults to `100.100.0.0/16`,
  the platform-reserved range the ACA ingress connects from (not the VNet).
  If you change the environment's platform-reserved CIDR, change this too, or
  requests loop on 307.
- **`uuid-ossp`** must stay in `database_config.extensions`: DBOS's
  system-schema migration creates it.
- **Consumption sizing.** cpu:memory is fixed at 1:2 and capped at
  4 vCPU / 8 GiB. For a bigger worker add a dedicated workload profile (see
  `examples/complete`).
- **Environments need a sandbox.** A Container Apps app or job cannot
  build the cell an agent environment's commands run in. With
  `butterfly_config.environments` their workers run in Container Apps
  Sandboxes; without it environment requests are answered `no_cell`
  ([Environments](#environments)).
- **Worker scratch** is two ephemeral `EmptyDir` volumes at `/data` and
  `/var/lib/datafold`, floor and burst alike, bounded by the replica's
  ephemeral storage and per replica: a diff recovered on another worker
  starts over rather than resuming from disk.
- **Key Vault is public-endpoint, RBAC-only**, because Container Apps
  resolves Key Vault references from the platform.
- **One telemetry bridge, optional.** `otel_config.collector` is the only
  thing the module runs that is not the app: a stock OpenTelemetry Collector
  that carries the app's OTLP to Azure Monitor with the module's identity.
  It reads what the app sends it and nothing else.
- **No LLM credentials.** LLM provider keys are not wired through this
  module. `extra_env_vars` is plain configuration, not a place for secrets.

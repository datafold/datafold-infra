# Butterfly on Google Cloud Run

Terraform module that runs Datafold Butterfly on **Cloud Run** against
**Cloud SQL for PostgreSQL**, behind a global external Application Load
Balancer with mandatory TLS.

One container image runs in four roles: `server` (web/API, a fixed instance
count), `dbos_worker` (background workflows, one fixed set of floor workers
per worker class), `migrate` (schema migrations, one-shot) and `manage`
(one-shot `manage.py` commands).

## What it deploys

| File | Resources |
|---|---|
| `apis.tf` | Enables run, sqladmin, compute, servicenetworking, secretmanager, artifactregistry, iam, logging (toggle with `enable_apis`; never disabled on destroy) |
| `network.tf` | Custom-mode VPC and one subnet (Private Google Access), Private Service Access range + peering for Cloud SQL, Cloud Router, Cloud NAT with an optional static egress IP |
| `sql.tf` | Cloud SQL PostgreSQL 17 (default `db-custom-2-7680`, zonal, PD-SSD 50 → 200 GB autogrow), private IP only, TLS required, daily backups + PITR, deletion protection, `max_connections = 400`; one user owning one database |
| `secrets.tf` | Secret Manager: `<name>-db-url`, `-db-password`, `-db-encryption-key`, `-install-password` (+ two `sudo-*` placeholders when `butterfly_config.sudo` is set) |
| `iam.tf` | Service account `<name>-run`: secret accessor on exactly those secrets, log writer |
| `run.tf` | Jobs `<name>-migrate` and `<name>-manage`; service `<name>-server` (port 5000, exactly `server.instances` instances); one Cloud Run **worker pool** `<name>-worker-<class>` per worker class at exactly `instances` floor workers (or, with `mode = "service"`, a v2 service at that count). Every role uses Direct VPC egress. See [Scaling](#scaling) |
| `lb.tf` | Static IPv4, serverless NEG → backend service → HTTPS proxy (TLS 1.2+, MODERN policy) on :443; :80 is a redirect-only URL map; certificate managed by Google or imported |

The module manages **no DNS** and creates **no container registry**.

## Prerequisites

- Terraform ≥ 1.11, google provider 7.18 or later (< 8), credentials with
  Owner (or equivalent) on the project — Application Default Credentials
  (`gcloud auth application-default login`) work.
- The Butterfly image in an Artifact Registry Docker repository
  (see [Image](#image)). Datafold provides access to the image. Use a build
  from 2026-10-09 or later: the workers rely on worker pools
  (`DATAFOLD_WORKER_ROLE`, `DATAFOLD_WORKER_POOL`) and on taking a unique
  executor id when none is set. A second worker class or `instances > 1`
  means more than one worker process, which is safe only with that build's
  executor lease.
- A hostname you control DNS for.
- A remote Terraform backend: the state contains the database password and
  the encryption key.

## Usage

```hcl
module "butterfly" {
  source = "git::https://github.com/datafold/datafold-infra.git//terraform/gcp/cloud-run?ref=terraform-gcp-cloud-run-v0.1.0"

  project_id = "my-project"
  region     = "us-central1"

  registry_config = {
    repository_url = "us-central1-docker.pkg.dev/my-project/butterfly/butterfly"
    tag            = "<tag or sha256:digest>"
  }

  butterfly_config = {
    hostname        = "butterfly.example.com"
    create_services = false # true after the first migrate
  }
}
```

A Terraform Registry address will be published later; until then use the
git source pinned to a release tag. See [`examples/minimal`](examples/minimal)
and [`examples/complete`](examples/complete).

The module has no provider block. Configure `google` in the calling
configuration and set `default_labels` there to label the resources that
take no `labels` argument (VPC, subnet, router, load balancer pieces).

## Deployment flow

Run every step from the calling configuration. `commands` is an output map
of ready-to-run one-liners: `terraform output -json commands | jq -r .<key> | sh`.

1. **Infrastructure** — `butterfly_config.create_services = false`, then
   `terraform apply`. Creates the network, Cloud SQL (≈ 10 min), secrets,
   jobs and the load balancer. The LB IP is known from here on.
2. **DNS** — create the A record from `terraform output dns_records`. With
   a managed certificate, provisioning starts once it resolves.
3. **Migrate** — `commands.migrate` (`gcloud run jobs execute … --wait`).
   Idempotent; run it again after every image change, before the services
   roll. Exit codes in `commands.migrate_logs` ("Container called exit(N)"):
   `0` schema at head, `100`/`101` lock timeout or concurrent migrator → run
   again, `1` failed → read the log.
4. **Services** — set `create_services = true`, `terraform apply`. Creates
   the server, one worker pool per class and the NEG behind the load
   balancer.
5. **Certificate** — `commands.cert_status`. A managed certificate goes
   ACTIVE 15–60 min after the A record resolves; until then :443 answers
   TLS errors by design.
6. **Install** — open `https://<hostname>/setup` and log in with the
   install password (`commands.install_password`). Then run
   `commands.manage` once (`installation set-new-deployment-params --force`)
   to store the hostname in the installation settings.

**Smoke test before DNS**: set `butterfly_config.server.access_mode = "iam"`
(ingress all, invoker IAM enforced, the LB answers 403), apply, run
`commands.server_proxy` and curl `localhost:8080/livez`. Set it back to
`"lb"` afterwards. No `allUsers` binding is ever created.

## Inputs

| Name | Required | Description |
|---|---|---|
| `project_id` | yes | Project to deploy into |
| `region` | no (`us-central1`) | Region for Cloud Run, Cloud SQL, subnet, NAT |
| `name` | no (`butterfly`) | Prefix for every resource name (≤ 20 chars) |
| `enable_apis` | no (`true`) | Enable the required Google APIs |
| `labels` | no (`{}`) | Labels on resources that support them |
| `registry_config` | yes | `repository_url` (no tag) and `tag` (tag or `sha256:` digest) |
| `butterfly_config` | yes | `hostname` (required), `create_services`, `environment`, `forwarded_allow_ips`, `extra_env_vars`, `sudo`; `server` (size, `instances`, `concurrency`, `web_workers`, `access_mode`); `workers` (a map of worker classes: `queues`, `instances`, `mode`, size); `migrate` and `manage` (size). See [Scaling](#scaling) |
| `network_config` | no | `subnet_cidr` (`10.61.0.0/20`), `psa_cidr` (`10.61.16.0/20`), `nat_static_ip`, `nat_log_filter` |
| `database_config` | no | Cloud SQL version, tier, HA, disk, backups, maintenance, `max_connections` (≥ 400), deletion protection |
| `lb_config` | no | SSL policy profile / minimum TLS, request log sample rate |
| `certificate_config` | no | `source = "managed"` (default) or `"imported"` with `name` |
| `otel_config` | no | OTLP export (`endpoint`, null = off), `headers_secret`, `resource_attributes`, any other `OTEL_*` in `env`. See [Logs and telemetry](#logs-and-telemetry) |

Every attribute, its default and its validation is documented in
[`variables.tf`](variables.tf).

## Logs and telemetry

Butterfly writes every log record to stdout as one JSON object per line:
`timestamp`, `severity_text`, `severity_number`, `severity`, `level`, `body`,
`logger`, `trace_id` / `span_id`, `attributes` and `resource`. Cloud Run sends
stdout to **Cloud Logging**, where each line becomes a `jsonPayload`, so logs
work with no configuration. Cloud Logging takes the entry's severity from the
top-level `severity`, so the usual severity filter works:

```sh
gcloud logging read 'resource.type=("cloud_run_revision" OR "cloud_run_worker_pool" OR "cloud_run_job") AND severity>=ERROR' --project <project> --freshness 1h
```

Images from before `severity` was added to the record show severity `DEFAULT`;
filter those on `jsonPayload.severity_number>=17` instead.

OpenTelemetry export is **off** until `otel_config.endpoint` is set. Point it
at an OpenTelemetry Collector you run, reachable from the module's network
(inside it, peered, or public over https). The app pushes logs, metrics and
traces over OTLP (http/protobuf by default) and has no `/metrics` endpoint.
For Prometheus, let the collector expose or remote-write the metrics. To use
Google Cloud's own backends, the collector's `googlecloud` / `googlemanagedprometheus` exporters do it.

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

- **Resource attributes.** The app reports only process facts (`service.name`
  = `datafold-butterfly`, `service.instance.id`, `datafold.role`, …) and
  leaves the deployment's attributes to a collector. This module runs no
  collector, so it sets `deployment.environment.name`
  (`butterfly_config.environment`) and `datafold.deployment` (`name`) through
  `OTEL_RESOURCE_ATTRIBUTES`. Extend or override them with
  `otel_config.resource_attributes`. They also appear in the `resource`
  field of every stdout line.
- **Duplicate logs.** By default logs go to stdout *and* OTLP. Once the
  collector receives them, `env = { OTEL_LOGS_EXPORTER = "otlp" }` stops the
  stdout copy, after which Cloud Logging shows only output that bypasses the
  logger, such as interpreter crashes.
- **Credentials.** With `headers_secret = true`, set the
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

The default is a **single-zone** deployment: Cloud SQL runs `ZONAL` (one
instance, no standby), so a zone outage makes the database unavailable until
the zone recovers. Cloud Run itself is regional and needs no setting. For a
standby in a second zone, set `database_config.availability_type =
"REGIONAL"` (see [`examples/complete`](examples/complete)).

## Scaling

Every count in this module is fixed, and Terraform owns it. Nothing on Cloud
Run scales on load: change a number and apply.

### The server: a fixed count

`server.instances` (default 1) is the exact number of server instances:
Cloud Run's minimum and maximum instance counts are both set to it. Cloud
Run does not add server instances on load.

**Database connections are the ceiling.** Every server instance can open up
to ~210 connections (a pool of 10 with an overflow of 200 per process), and
every worker instance opens its own (a pool of 10 + overflow, DBOS's small
pool and the lease). Size `database_config.max_connections` (floor 400) for
`server.instances` plus every class's `instances`. Cloud SQL sizes memory
per connection, so more instances usually means a larger `tier` too.

### Workers: floor classes

`butterfly_config.workers` is a map of **worker classes**. A class names the
queues it serves, its size and `instances`, the number of workers it runs.
Each class is one Cloud Run worker pool `<name>-worker-<class>` at a manual
instance count of `instances`. Every worker in it is a **floor worker**:

| Variable | Value |
|---|---|
| `DATAFOLD_WORKER_ROLE` | `floor` |
| `DATAFOLD_WORKER_POOL` | the class key |
| `DATAFOLD_DBOS_QUEUES` | the class's `queues` (`queue[:slots],…`), when set |
| `DATAFOLD_EXECUTOR_ID` | never set |

A floor worker fires every `@df_scheduled` cron and never exits on its own.
Its startup and liveness probes are `GET /livez` on `liveness_port` (8091),
which answers 200 while crons fire. No executor id is pinned: every worker
process takes a unique one and holds a Postgres lease on it. When Cloud Run
stops a worker (a new revision, a roll, a crash), the other workers recover
its pending work about 1–2 minutes after its lease lapses. Cloud Run gives a
stopped instance 10 s after SIGTERM, so running workflows are not drained:
they are recovered.

**The default classes.** Without `workers`, the module runs three classes,
split by what their work consumes, so a diff that runs out of memory stops
only a `diffs` worker:

| Class | Queues | Size | Why this size |
|---|---|---|---|
| `scheduler` | `io`, `orchestration`, `monitors`, `compute`, `highmem` | 2 vCPU / 8 GiB | Crons, short work and the parents that mostly wait peaked under 1 GiB in production. The rest is for KG builds (`highmem`). |
| `diffs` | `storage`, `storagehigh`, `warehouse` | 8 vCPU / 32 GiB | A diff sizes itself to its slot's share: 32 GiB less a 20 % reserve, over two `storage` slots and one `storagehigh` slot, is ~8.4 GiB a diff. Scratch is memory on Cloud Run, so a diff's spill comes out of the same 32 GiB, Cloud Run's maximum. |
| `thunderbolt` | `thunderbolt`, `ci` | 4 vCPU / 16 GiB | Eight agent runs at once, each an LLM conversation, a repo clone and a sandbox; the clones are memory too. |

Setting `workers` replaces the whole map, so write out every class you
want, as [`examples/complete`](examples/complete) does.

**Keep diffs in a class of their own.** A diff sizes its memory from the
class's diff slots (`storage` and `storagehigh`) and treats the rest of the
worker as its own. In a class that also serves `thunderbolt`, `compute` or
`highmem`, a large diff takes the memory that work needs, and an
out-of-memory kill stops both.

The queue rules:

- **One class with `queues = null`** serves every queue a stock worker can
  (`workers = { all = {} }`): the cheapest layout, with no isolation
  between diffs and the rest.
- **More than one class**: every class lists its queues, a queue belongs to
  one class only, and together the lists must cover every queue the app
  enqueues onto. Cloud Run has no burst workers yet, so a queue that no
  class serves waits for ever; the module cannot check this, because it
  does not know the app's queues.
- **The scheduler class** is the one class that serves `io`: the single
  `queues = null` class, or the class whose `queues` names `io`. It must
  also name `orchestration`, because orchestration parents dispatch their
  children onto `io`. It must always have a floor worker, because only
  floor workers fire the crons; on Cloud Run every class has at least one
  (`instances ≥ 1`). A single class with explicit queues must name both.
  The default also gives the scheduler KG builds (`compute`, `highmem`); if
  those grow, move them to a class of their own.

The plan validates all of these except the coverage. The default classes
cover every stock queue. To change one class, write out the map with the
change. Two `diffs` workers:

```hcl
workers = {
  scheduler   = { queues = "io,orchestration,monitors,compute,highmem", cpu = "2", memory = "8Gi" }
  diffs       = { queues = "storage,storagehigh,warehouse", instances = 2, cpu = "8", memory = "32Gi" }
  thunderbolt = { queues = "thunderbolt,ci", cpu = "4", memory = "16Gi" }
}
```

| Knob | Effect |
|---|---|
| `instances` | Workers in the class: Cloud Run runs exactly that many. Capacity is the class's slots × `instances` |
| `queues` | What the class serves, and with `:slots` how many workflows of a queue one worker runs at once |
| `cpu` / `memory` | Per worker (`"4"` / `"16Gi"` for a class you define). Scratch files are memory on Cloud Run (below), so size diff classes for their largest diff |
| `mode` | `"pool"` (default) or the v2 service fallback `"service"`, at the same fixed count |

Changing the map and applying is the whole procedure. Adding a class starts
its pool; removing one deletes its pool, and the remaining workers recover
its running work through the lease; renaming a class creates a new pool, so
do it when nothing is running. Every class pulls the same image tag, which
DBOS needs (cron firings are stamped with the newest build and only that
build dequeues them).

**Cost.** Every class costs its `instances` × its size, all the time: a
floor worker has CPU always allocated whether or not it has work. At list
prices, an 8 vCPU / 32 GiB worker is about $18/day, a 2 vCPU / 8 GiB one
about $4.5/day; the default classes together are about $31/day. Keep large
classes at the count their peak needs.

**Caveats.**

- **Scratch is memory.** The Cloud Run filesystem is an in-memory overlay,
  so a diff's local files count against the worker's memory limit and a
  replacement instance starts clean. Large diffs need memory, up to Cloud
  Run's 32 GiB. Recent google provider versions expose a disk-backed
  `empty_dir` (`medium = "DISK"`) for Cloud Run; this module does not use
  it yet.
- **Not verified live.** This module's plan-only tests check the wiring.
  Floor classes with this environment (`DATAFOLD_WORKER_ROLE`,
  `DATAFOLD_WORKER_POOL`, no executor id) have not run on a real Cloud Run
  project.

### Bursts: a later Butterfly build

On Azure Container Apps (`terraform/azure/container-apps`), a class can
also **burst**:
run-to-completion workers (`DATAFOLD_WORKER_ROLE = burst`) that a pool
controller starts while the class's queues are busy. A burst fires no crons,
has no liveness probe, and exits 0 once the controller drains it or it has
idled for its linger time. On Cloud Run the pool controller will start those
bursts itself, as Cloud Run job executions. That code is not in Butterfly
yet, so this module has no `burst` setting, no controller and no burst jobs.
When it lands, it will look like this:

```
  queue ──► controller          <name>-controller, 1 instance, the database only
             │  target per class = ceil((running + queued) / slots) - live floors
             ▼
           Cloud Run Admin API  jobs.run on <name>-burst-<class>
             │
             ▼
           job executions       one burst worker each; the controller marks a
                                surplus burst draining, the burst exits 0
```

- One Cloud Run job `<name>-burst-<class>` per bursting class: the worker
  image and size, `DATAFOLD_WORKER_ROLE = burst`,
  `DATAFOLD_WORKER_LINGER_SECONDS`, no probes, a task timeout long enough
  for the longest diff (Cloud Run allows up to 168 hours), and retries for a
  burst that exits non-zero.
- The controller's identity gets the right to run exactly those jobs,
  scoped to each job, never project-wide.
- A burst's scratch is memory too, so a bursting diff class needs the same
  memory as its floor.

## Upgrading from v0.1

v0.1 ran one worker (`butterfly_config.worker`) with a pinned executor id,
and the server scaled between `min_instances` and `max_instances`. Move the
settings by hand:

| v0.1 | Now |
|---|---|
| `server.min_instances`, `server.max_instances` | `server.instances` (fixed) |
| `worker = { … }` | `workers`: three classes by default ([Scaling](#scaling)) |
| `worker.executor_id` | gone: every worker takes a unique id |
| output `services.worker` | `services.workers.<class>` |
| `commands.worker_describe`, `commands.roll_worker` | `worker_commands.<class>.describe` / `.roll`, `commands.roll_workers` |

Terraform drops object attributes it does not know without an error, so a
leftover `worker = { … }` or `min_instances` is ignored silently. The v0.1
worker becomes the `scheduler` class: its pool's name changes from
`<name>-worker` to `<name>-worker-scheduler`, so the apply replaces it and
adds the `diffs` and `thunderbolt` pools. The new workers recover the old
one's pending work through the executor lease. Upgrade the image to a
build from 2026-10-09 or later first.

## Outputs

`public_url`, `lb_ip`, `dns_records`, `nat_egress_ip`, `network`, `sql`,
`image`, `service_account`, `jobs`, `services` (`server` and `workers` by
class), `worker_classes` (per class: name, mode, queues, `instances`, size),
`certificate`, `secret_ids`, `commands`, `worker_commands` (per class:
`logs`, `describe`, `roll`), `project`, `region`.

## Image

Cloud Run pulls from Artifact Registry (or Docker Hub). Create a Docker
repository once and copy the image you received from Datafold into it:

```sh
gcloud artifacts repositories create butterfly --repository-format=docker \
  --location=us-central1 --project=my-project
gcloud auth configure-docker us-central1-docker.pkg.dev
docker pull --platform linux/amd64 <source-image>:<tag>
docker tag  <source-image>:<tag> us-central1-docker.pkg.dev/my-project/butterfly/butterfly:<tag>
docker push us-central1-docker.pkg.dev/my-project/butterfly/butterfly:<tag>
```

A repository in **another** project works too: grant
`roles/artifactregistry.reader` on it to the Cloud Run service agent of
`project_id`, `service-<PROJECT_NUMBER>@serverless-robot-prod.iam.gserviceaccount.com`.

An upgrade migrates before the services roll: push the new tag, change
`registry_config.tag`, then

```sh
terraform apply -target=module.butterfly.google_cloud_run_v2_job.migrate
terraform output -json commands | jq -r .migrate | sh
terraform apply   # server, every worker class and the manage job move to the new tag
```

**Automatic updates.** [`examples/image-sync`](examples/image-sync) does the
two steps above on a schedule. By default, it runs every two hours. A Cloud Run
job copies each new Datafold build into the repository. Then it runs the
migration and deploys the new build. The deployment uses
`registry_config.tag = "current"`. For the design and for failures, refer to
[`docs/image-sync.md`](../../../docs/image-sync.md).

## Secrets

Terraform generates the database password, the database encryption key and
the install password into Secret Manager. Cloud Run resolves
`version = "latest"` **when an instance starts**, so after adding a secret
version roll the services (`commands.roll_server`, `commands.roll_workers`
or one class's `worker_commands.<class>.roll`).

- `db-encryption-key` encrypts columns in the database. It must never
  change for the life of the database: **back it up outside GCP.** The
  module guards it with `prevent_destroy` and `deletion_protection`.
- `sudo-google-client-id` / `sudo-google-client-secret` exist only when
  `butterfly_config.sudo` is set (Datafold support panel). They start as
  `REPLACE_ME`; Terraform never overwrites them:

  ```sh
  printf %s '<client id>'     | gcloud secrets versions add butterfly-sudo-google-client-id     --data-file=- --project my-project
  printf %s '<client secret>' | gcloud secrets versions add butterfly-sudo-google-client-secret --data-file=- --project my-project
  ```

## Operations

- **Run a manage.py command**: Cloud Run has no exec; every command is one
  execution of the manage job (≈ 2–3 min including the cold start). Pass the
  full argv after the role with `|` as delimiter, so arguments may contain
  commas:

  ```sh
  gcloud run jobs execute butterfly-manage --project my-project --region us-central1 --wait \
    --args='^|^manage|database|is-up-to-date'
  ```

  The image has `python` and `curl`, but no `psql`.
- **Import a certificate** (certbot, your CA, …): global certificates are
  immutable, so a renewal is a new upload with a new name:

  ```sh
  gcloud compute ssl-certificates create butterfly-2026-10 --global --project my-project \
    --certificate fullchain.pem --private-key privkey.pem
  ```

  Set `certificate_config = { source = "imported", name = "butterfly-2026-10" }`,
  apply (the proxy swaps without downtime), then delete the old certificate.
- **Restart a worker class**: `worker_commands.<class>.roll` creates a new
  revision (`commands.roll_workers` does every class); it changes template
  labels only, never the instance count. Cloud Run gives the old instances
  10 s after SIGTERM; running workflows are not drained but left pending,
  and the other workers recover them through the executor lease about a
  minute later.
- **Logs**: Cloud Logging, `commands.{server,worker,migrate,manage}_logs`
  (`worker_logs` covers every class; `worker_commands.<class>.logs` one).
- **Scaling**: [Scaling](#scaling). Change `server.instances` or a class's
  `instances` and apply. `worker_classes` shows each class's queues and
  count; `worker_commands.<class>.describe` shows the pool's
  `scaling.manualInstanceCount`.
- **Destroy**: the encryption key and Cloud SQL are protected on purpose.
  To tear a deployment down completely:
  1. apply with `database_config.deletion_protection = false`;
  2. `terraform state rm` the three encryption-key resources
     (`module.<name>.random_password.db_encryption_key`,
     `module.<name>.google_secret_manager_secret.db_encryption_key`,
     `module.<name>.google_secret_manager_secret_version.db_encryption_key`);
  3. `terraform destroy`;
  4. delete the `<name>-db-encryption-key` secret with `gcloud secrets delete`
     once you are sure you no longer need the data.

  Deleting the Private Service Access connection right after Cloud SQL can
  fail while Google releases the range; wait a few minutes and run destroy
  again. Cloud SQL blocks a deleted instance's name for about a week, which
  is why `database_config.name_suffix` (default on) adds a random suffix.

## Design notes and limits

- **TLS only.** :80 is a redirect-only URL map with no backend,
  `DATAFOLD_ENFORCE_HTTPS` is always true and a certificate always exists.
- **Direct database connections.** No Cloud SQL Auth Proxy and no managed
  connection pooling: DBOS needs session-level advisory locks and
  LISTEN/NOTIFY, which a transaction pooler breaks.
- **One worker pool per class, no pinned executor id.** A class runs
  exactly `instances` floor workers in one pool, a count Terraform owns;
  every worker takes a unique executor id and the executor lease hands a
  stopped worker's work to the others ([Scaling](#scaling)).
- **Worker scratch is memory.** The Cloud Run filesystem is an in-memory
  overlay, so scratch files count against the instance's memory limit, and
  a replacement instance starts clean. Very large diffs need a bigger class
  size or a mounted volume (not in this module).
- **Trusted proxy.** `forwarded_allow_ips = 169.254.0.0/16` matches Cloud
  Run's front-end proxy. If `/setup` redirects to itself (307 loop), this
  value is wrong for your environment.
- **Rough cost** at defaults (list price, one server instance and one
  worker of each class): ≈ $36/day for server + workers with CPU always
  allocated, ≈ $3.5/day for Cloud SQL, ≈ $2/day for NAT, static IPs and
  forwarding rules, plus traffic. Each extra server or worker instance adds
  its own ([Scaling](#scaling)).

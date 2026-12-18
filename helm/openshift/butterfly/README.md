# Butterfly on OpenShift (Helm chart)

A Helm chart that deploys Datafold Butterfly into an OpenShift project. It
works with any OpenShift 4.20 or newer: self-managed OpenShift Container
Platform, ROSA, Azure Red Hat OpenShift or OpenShift Dedicated. It runs under
the default `restricted-v2` security context constraint (SCC), or under a
stricter one that you name. The workers that run agent code are the one
exception: they run under an SCC that lets each agent command run in a
sandbox of its own ([Cells](#cells)): OpenShift's `nested-container` on 4.20
or newer, or on older clusters an SCC shipped with the chart
([`scc/butterfly-cells.yaml`](scc/butterfly-cells.yaml)) that a cluster
administrator creates. With cells off, any OpenShift 4.14 or newer works.

The chart deploys the application only. The database, the image registry and
the namespace are yours: this is the usual split on a shared OpenShift
cluster, where a platform team owns the cluster and the projects.

The chart can be installed with `helm`, by Flux (a `HelmRelease`) or by Argo
CD; all three run the migrate hook before the services roll. It can also be
rendered with `helm template` and applied as plain manifests, by `oc apply`
or a GitOps tool, by a user who administers the namespace and nothing else
([Install without Helm](#install-without-helm)). No part of the chart reads
the cluster while it renders (no `lookup`).

## What it deploys

| Resource | Name | Notes |
|---|---|---|
| Deployment + Service | `<release>-server` | gunicorn on :5000, `instances` replicas, a PodDisruptionBudget with more than one (one Ready pod away at a time; a pod that is not Ready can always be evicted) |
| Deployment per worker class | `<release>-worker-<class>` | Floor workers; scratch volumes at `/data` and `/var/lib/datafold`; a PodDisruptionBudget with more than one instance |
| Job (pre-install, pre-upgrade hook) | `<release>-migrate` | The schema migration; the services change only after it succeeds. With `butterfly.migrate.hook: false` an ordinary Job, `<release>-migrate-<hash>`, that the server and the workers wait for |
| ServiceAccounts | `<release>-server`, `-worker`, `-migrate` | One per workload; no API token mounted. With `cells.mode: custom-scc` also `-worker-cells`, for the cell classes |
| Route (or Ingress) | `<release>` | Edge TLS, plain HTTP redirected |
| NetworkPolicies | `<release>-default-deny-ingress`, `-server-ingress` (`-egress` optional) | Only the router reaches the server |
| Role + RoleBindings | `<release>-scc` | Only with `scc.name`: `use` of that one SCC |
| Role + RoleBinding | `<release>-scc-cells` | With cells (the default): `use` of the cells SCC for the cell classes' ServiceAccount |

`<release>` is the Helm release name, or `<release>-butterfly` when the
release name does not contain `butterfly`.

The chart creates no Secret, no PersistentVolumeClaim that outlives a pod, no
ClusterRole and no cluster-scoped object.

## Prerequisites

- OpenShift 4.14 or newer (4.16 for `expose.route.externalCertificateSecret`).
  Cells in the default mode, `nested-container`, need 4.20 or newer; on
  older clusters use `cells.mode: custom-scc`.
- For cells, three things only a cluster administrator can give: the SCC,
  `use` of it for whoever installs, and a namespace whose Pod Security level
  allows an unconfined seccomp profile. [Cells](#cells) has the commands for
  each mode, and what fails without them. Without them, set
  `cells.enabled: false`.
- A project (namespace) to install into.
- PostgreSQL 17 or newer that the pods can reach. Each server replica may open
  about 210 connections, so `max_connections` must be 400 or more. TLS is
  required, and connections must be session-scoped: no PgBouncer or other
  pooler in transaction mode. The `uuid-ossp` extension must be allowed (on
  Azure Flexible Server: add it to `azure.extensions`).
- When the login has `CREATEROLE` but is not a superuser (most managed
  services), run this once before the first install,
  or the first migration fails with `must be able to SET ROLE`:

  ```sql
  ALTER ROLE <login> SET createrole_self_grant = 'set, inherit';
  ```

- The Butterfly image in a registry that the nodes can pull from
  ([docs/image-sync.md](../../../docs/image-sync.md)).
- A Secret in the project with three keys (see [Secrets](#secrets)).

## Usage

```sh
oc project butterfly

oc create secret generic butterfly \
  --from-literal=DATAFOLD_DATABASE_URL='postgresql://butterfly:…@db.example.com:5432/butterfly?sslmode=require' \
  --from-literal=DATAFOLD_DB_ENCRYPTION_KEY="$(openssl rand -hex 32)" \
  --from-literal=DATAFOLD_INSTALL_PASSWORD="$(openssl rand -hex 16)"

helm upgrade --install butterfly helm/openshift/butterfly \
  --namespace butterfly \
  --values my-values.yaml \
  --timeout 30m
```

`my-values.yaml` needs at least the values in
[`examples/minimal/values.yaml`](examples/minimal/values.yaml). Keep the
encryption key somewhere outside the cluster too: every encrypted column
depends on it, and a new key makes them unreadable.

Then open `https://<hostname>/setup`, give the install password and create
the first organization and administrator.

With Flux, point a `HelmRelease` at this chart (a `GitRepository` source on a
release tag) and set `spec.timeout: 30m`, so the migrate hook has time to
finish.

### Install without Helm

To keep the rendered manifests in Git, or to install with nothing but `oc
apply`, render the chart with `helm template` and set
`butterfly.migrate.hook: false`:

```sh
helm template butterfly helm/openshift/butterfly \
  --namespace butterfly \
  --values my-values.yaml \
  --set butterfly.migrate.hook=false > butterfly.yaml
oc apply -n butterfly -f butterfly.yaml
```

`--namespace` is needed: the RoleBindings name their ServiceAccounts with it.
Rendering talks to no cluster, and applying needs no more than the `admin`
role in the namespace, plus `use` of the SCCs that the chart's Roles grant
(see [Cells](#cells), step 2, and [A stricter SCC](#a-stricter-scc)).

Applying the same file again changes nothing: the chart writes memory the
way the API server stores it (`8Gi`, not `8192Mi`). Write your `cpu` values
that way too (`1`, not `1000m`; `500m`, not `0.5`), or `oc apply` and GitOps
tools see a difference on every sync.

What changes with `hook: false`:

- The migrate Job is an ordinary resource named
  `<release>-migrate-<hash>`, where the hash is that of its pod template. A
  Job's pod template cannot be changed, so a new image or any other setting
  makes a new Job, which migrates the database or finds it already at head
  and exits 0. Earlier Jobs stay until you delete them (a GitOps tool that
  prunes deletes them): `oc get jobs -l app.kubernetes.io/component=migrate`.
- Nothing orders that Job before the server and the workers, so each of
  their pods starts with an init container, `wait-for-schema`, that waits
  until the database schema is at the head of its own image (`manage.py
  database is-up-to-date`). During an upgrade the new pods wait while the old
  ones keep running (`maxUnavailable: 0`). A worker that starts in the few
  seconds between the end of the schema migration and the end of the
  Job's second step (the DBOS tables) can fail once and restart.
- The migrate ServiceAccount, and with `scc.name` the Role and the migrate
  RoleBinding, keep their Helm hook annotations. `oc apply` ignores them, and
  a Helm release moved from one mode to the other keeps these objects. A
  tool that reads Helm hook annotations in plain manifests (Argo CD does)
  creates them before the rest, as it does with the hook.

Two checks need the cluster, and `helm template` does not have it:

- **Pod Security.** A namespace that enforces Pod Security `restricted` or
  `baseline` refuses the cell classes' pods ([Cells](#cells), step 3). The
  chart does not read the namespace; the only sign is an event on the
  ReplicaSet (`oc describe rs -l app.kubernetes.io/component=worker-scheduler`):
  `violates PodSecurity "restricted:latest": seccompProfile`.
- **The OpenShift version** for `cells.mode: nested-container` (4.20 or
  newer). The chart checks `.Capabilities.KubeVersion` when it renders for
  OpenShift: with `helm install`, and with `helm template --api-versions
  security.openshift.io/v1 --kube-version <the cluster's Kubernetes
  version>`. Without those flags, `helm template` uses Helm's built-in
  versions and skips the check.

### Examples

| Example | What it shows |
|---|---|
| [`examples/minimal`](examples/minimal) | The values every install needs |
| [`examples/rosa`](examples/rosa) | A full test deployment on ROSA with Terraform: RDS, the namespace with Pod Security Admission `restricted`, the Secret, a stricter SCC and the chart |

## Values

The groups match the Terraform modules' `*_config` inputs. `values.yaml` has
a comment on every value.

| Group | Terraform equivalent | Holds |
|---|---|---|
| `image` | `registry_config` | `repository`, `tag` or `digest`, `pullSecrets` |
| `secrets` | (Secrets Manager / Key Vault in the modules) | `existingSecret`, and the key names in it |
| `butterfly` | `butterfly_config` | `hostname`, `environment`, `logLevel`, `forwardedAllowIps`, `extraEnv`, `sudo`, `server`, `workers`, `migrate` |
| `otel` | `otel_config` | `endpoint`, `headersFromSecret`, `resourceAttributes`, `env` |
| `expose` | `alb_config` / custom domain | `type` (route, ingress, none), the Route's timeout, certificate, labels |
| `networkPolicy` | security groups | The router's namespace selector, extra sources, optional egress rules |
| `scc` | none | The name of a stricter SCC to run under |
| `cells` | none | `enabled` (default true), `mode` (`nested-container` or `custom-scc`), the SCC and (`nested-container` only) the UID of the workers that build cells; `butterfly.workers.<class>.cells` overrides one class |
| `scratch` | `ephemeral_storage_gib` | `ephemeral` PVCs or `emptyDir` for worker scratch |

Every value is checked when the chart renders. A wrong value fails `helm
template`, `helm install` or the Flux reconciliation with a message that says
what to change (`templates/_validate.tpl`).

### Sizing

`cpu` is the request (no CPU limit). `memoryMiB` is the limit, and it is
passed to the app as `DATAFOLD_MEMORY_LIMIT_BYTES`: the app sizes in-memory
work from it, so the limit must be set. `memoryRequestMiB` defaults to the
limit; lower it on a small cluster. `migrate` takes the same three settings.

An upgrade needs room next to the running release: first for the migrate
Job, then for a second pod of every worker class (`maxSurge: 100%`) and one
more server pod. Size the requests so that the release plus that surge
fits, or an upgrade waits on a Pending pod until the Helm timeout.

The default worker classes are the same as in the Terraform modules:

| Class | Queues | cpu | memory | scratch (data / lib) |
|---|---|---|---|---|
| `scheduler` | `io,orchestration,monitors,compute,highmem` | 2 | 8 GiB | 20 / 10 GiB |
| `diffs` | `storage,storagehigh,warehouse` | 4 | 30 GiB | 180 / 20 GiB |
| `thunderbolt` | `thunderbolt,ci` | 2 | 16 GiB | 20 / 30 GiB |

Helm merges your `workers` into these key by key. To drop a default class,
set it to null and move its queues to another class:

```yaml
butterfly:
  workers:
    thunderbolt: null
    scheduler:
      queues: io,orchestration,monitors,compute,highmem,thunderbolt,ci
```

The rules are the modules' rules: with more than one class every class names
its queues, a queue belongs to one class, and exactly one class serves `io`,
together with `orchestration`.

### Worker availability

Each class runs `instances` pods (1 by default). With one, a class's queues
wait while its pod restarts, is evicted or moves during a node drain or a
cluster upgrade; the work in flight is not lost: the replacement pod takes it
over. Set `instances: 2` (or more) on a class to keep its queues served
through that:

```yaml
butterfly:
  workers:
    scheduler: { instances: 2 }
    diffs: { instances: 2 }
    thunderbolt: { instances: 2 }
```

- **Handover.** Every worker holds a Postgres lease on its own id. When a pod
  stops without finishing (killed, evicted, out of memory), another worker,
  of any class, re-enqueues its pending work once the lease has expired and
  45 seconds more have passed (about two minutes after the pod died), and a
  pod of the right class runs it: the other pod of the class, or the
  replacement if it is up first. An agent command that was running comes
  back to the agent as interrupted, and the agent's environments come back
  on the pod that runs them next, from their latest save. A pod that is
  stopped normally drains first (up to 90 seconds). Scheduled jobs fire once
  whatever the number of pods.
- **Placement.** The pods of a class prefer different nodes (a soft pod
  anti-affinity on `kubernetes.io/hostname`). On a cluster with one node they
  still run, together. An `affinity.podAntiAffinity` in your values replaces
  the chart's.
- **Disruptions.** With more than one pod the chart adds a
  PodDisruptionBudget per class with `maxUnavailable: 1`, so a drain takes
  one pod of a class at a time. A pod that is not Ready can always be
  evicted (`unhealthyPodEvictionPolicy: AlwaysAllow`), so a class whose pods
  all fail does not block a drain or a cluster upgrade.
  `oc apply` prints `configured` for these on every apply, because kubectl
  always resends a PodDisruptionBudget's selector; nothing changes (`oc
  diff` is empty).
- **Capacity.** Each pod runs the class's queue slots, so two pods are twice
  the memory, the scratch volumes, the warehouse connections and, for
  Thunderbolt, the concurrent LLM calls: the LLM concurrency limit and the
  spend-cap checks are per process. A rollout starts a second set of pods
  beside the first (`maxSurge: 100%`), so leave room for twice the class.
- **Scratch is per pod.** Nothing on `/data` or `/var/lib/datafold` outlives
  its pod. Work that moves to another pod starts over there; a chunked diff
  starts again from the beginning.

## Secrets

The chart reads one Secret, `secrets.existingSecret`, and never creates it, so
the values never pass through Helm or its release history. The keys:

| Key (default name) | Content | Required |
|---|---|---|
| `DATAFOLD_DATABASE_URL` | `postgresql://<login>:<password>@<host>:5432/<db>?sslmode=require` | Yes |
| `DATAFOLD_DB_ENCRYPTION_KEY` | A random string of 64 characters. **Never change it.** | Yes |
| `DATAFOLD_INSTALL_PASSWORD` | The password for the first-run `/setup` page | Yes |
| `DATAFOLD_SUDO_GOOGLE_CLIENT_ID`, `DATAFOLD_SUDO_GOOGLE_CLIENT_SECRET` | Google OAuth client for the admin panel | Only with `butterfly.sudo` |
| `OTEL_EXPORTER_OTLP_HEADERS` | `key=value,…` for the OTLP endpoint | Only with `otel.headersFromSecret` |

Rename a key with `secrets.keys.<name>` when your Secret uses other names.

## Security

The chart is written for the `restricted-v2` SCC and the Pod Security
Admission `restricted` profile, and for these controls of the CIS Kubernetes
Benchmark:

| Control | How |
|---|---|
| No root, arbitrary UID | No pod sets `runAsUser`, `runAsGroup` or `fsGroup`; OpenShift assigns them from the project's range. `runAsNonRoot: true`, seccomp `RuntimeDefault`, all capabilities dropped, no privilege escalation, in every container. The exception is the workers that build cells ([Cells](#cells)): the worker container without the runtime's seccomp filter, the SELinux type `container_engine_t`, and with `cells.mode: nested-container` a user namespace and UID 1000 |
| Read-only root filesystem | `readOnlyRootFilesystem: true` on every container, the cell classes' worker container included; the app writes only to emptyDirs and the workers' scratch ([Read-only root filesystem](#read-only-root-filesystem)) |
| 5.1.2 Minimize access to secrets | No Role reads Secrets. The one exception is optional: the router reads the Route's certificate Secret, by name |
| 5.1.3 No wildcards in Roles | The only Roles name one resource each (`resourceNames`) |
| 5.1.4 Minimize access to create pods | No ServiceAccount of the chart can create anything |
| 5.1.5 Dedicated service accounts | One per workload, never `default` |
| 5.1.6 No service account token | `automountServiceAccountToken: false` on the accounts and the pods |
| 5.3.2 NetworkPolicies | Deny all ingress; only the router reaches the server's port |
| HTTPS only | The Route terminates TLS and redirects HTTP; the app enforces HTTPS (`DATAFOLD_ENFORCE_HTTPS`) |

### A stricter SCC

Set `scc.name` to run every pod under an SCC that a cluster administrator
made. The chart creates a Role that allows `use` of that one SCC, binds it to
its three ServiceAccounts, and puts the `openshift.io/required-scc`
annotation on every pod, so admission fails instead of falling back to
another SCC. The SCC must allow what the pods need: the volume types
`emptyDir`, `ephemeral`, `persistentVolumeClaim`, `projected` and `secret`, a
`MustRunAs` fsGroup, and seccomp `runtime/default`.
[`examples/rosa`](examples/rosa) makes such an SCC.

### Cells

Agents run their commands, environments, quality gates, hooks and custom
tools in a **cell**: a sandbox that the worker builds with bubblewrap for each
command, with its own user, mount, PID, network, IPC and UTS namespaces, its
own seccomp filter, no `/proc`, a read-only image, and no network except what
the worker hands it. Worker secrets, other runs' files, the database and the
internet are out of its reach. Building one needs two things that OpenShift's
defaults refuse:

- **Namespace creation.** The runtime's default seccomp profile
  (`RuntimeDefault`) refuses `unshare` and `clone` with namespace flags.
- **Mounts.** SELinux's `container_t` domain refuses the mounts a sandbox is
  made of (bubblewrap stops at `Can't mount devpts on /dev/pts`).

So with `cells.enabled` (the default) the worker classes that run agent code
(those that serve `orchestration`, where agent environments run, or
`thunderbolt` or `ci`) run under an SCC that allows both, in one of two
modes (`cells.mode`). Nothing else changes, and every other pod keeps the
`restricted-v2` contract (or `scc.name`).

| | `nested-container` (default) | `custom-scc` |
|---|---|---|
| OpenShift | 4.20 or newer | 4.14 or newer; for 4.19 and older, where pod user namespaces are not generally available |
| SCC | OpenShift's own `nested-container` | `butterfly-cells`, which a cluster administrator creates from [`scc/butterfly-cells.yaml`](scc/butterfly-cells.yaml) (`cells.scc` names another) |
| User namespace | yes: `hostUsers: false` | no: the node's |
| User | `cells.uid` (1000, the image's user) inside the user namespace, an unprivileged UID on the node | the project's arbitrary UID, like every other pod |
| SELinux type | `container_engine_t` (set by the SCC) | `container_engine_t` (set by the SCC); the MCS level is the namespace's |
| Seccomp, worker container | `Unconfined` | `Unconfined` |
| ServiceAccount | `<release>-worker` | `<release>-worker-cells`, which only the cell classes use |
| Init container, capabilities, privilege escalation | unchanged: `RuntimeDefault`, `ALL` dropped, none | the same |

The pods ask for their SCC by the `openshift.io/required-scc` annotation, so
admission fails rather than falling back to another SCC.

`butterfly-cells` is `restricted-v2` with three differences: it also allows
an `unconfined` seccomp profile, it sets the SELinux type
`container_engine_t`, and it allows no added capability (`restricted-v2`
allows `NET_BIND_SERVICE`). Its UID range, host access, privilege escalation
and dropped capabilities are `restricted-v2`'s, and it allows only the two
volume types the cell workers mount (`emptyDir`, `ephemeral`). Because it asks
nothing more of a pod than `restricted-v2` does, OpenShift would pick it
first for any pod of an account that may use it. That is why the cell classes
run under an account of their own in this mode: the other worker classes
cannot use it.

**The trade-off.** On the cell classes, the host-side syscall and mount
controls are relaxed for the whole worker process, not only for the cells:
the runtime's seccomp filter is off, and SELinux runs it as
`container_engine_t`. The boundary for agent and customer code is the cell
itself: bubblewrap's namespaces and the cell's own seccomp filter on every
command. That worker process also holds the database URL and the encryption
key, and the class that serves `orchestration` also runs the crons, the
monitors and in-database diffs. What remains around that process:

- With `nested-container`: the user namespace (root inside it is nobody on
  the node), no capabilities, no privilege escalation, the NetworkPolicies.
- With `custom-scc`: no user namespace, so the process runs as the project's
  UID on the node itself. It is still not root and has no capabilities and no
  privilege escalation (no setuid binary can raise it), SELinux still gives
  it the namespace's MCS categories, and the NetworkPolicies apply. What it can reach that a `restricted-v2` pod
  cannot: every system call the kernel has, and the creation of unprivileged
  user namespaces (bubblewrap needs it). A kernel flaw behind either one is
  the exposure this mode adds over `nested-container`.

In both modes the SCC allows `Unconfined` for any container of a pod that
uses it; only the chart limits it to the worker container. Anyone who may
create pods in the namespace can name the cells ServiceAccount and get the
same, so keep that right to the team that runs Butterfly. If none of this is
acceptable on your cluster, set `cells.enabled: false`: agents then refuse
every command that must run in a cell, with the reason, and never run it
outside one.

**What a cluster administrator gives, and what fails without it**:

1. **The SCC.** `nested-container` ships with OpenShift 4.20 and newer. When
   the chart renders for OpenShift (`helm install` and `upgrade`, or `helm
   template` with the flags in [Install without Helm](#install-without-helm)),
   it fails in that mode on an older one (Kubernetes below 1.33) before
   anything changes.
   For `custom-scc`, the administrator creates the SCC once per cluster:
   `oc apply -f scc/butterfly-cells.yaml`. Without the SCC (`helm template`,
   Flux, Argo CD, or `custom-scc`), SCC admission refuses the cell classes'
   pods (the events of their ReplicaSet, `oc describe rs`, say so), the
   rollout waits, and every other workload runs.
2. **`use` of it, for whoever installs.** The chart creates
   `<release>-scc-cells`, a Role that lets the cell classes' ServiceAccount
   use the SCC. Kubernetes lets only someone who may use the SCC create that
   Role, so a user without it sees `helm install` fail with `is attempting
   to grant RBAC permissions not currently held`. Install as a cluster
   administrator, or have one grant the installing user (with Flux, its
   helm-controller's ServiceAccount) `use` in this namespace only. The Role
   is an ordinary resource of the release, so `helm rollback` and `helm
   uninstall` take it back.
3. **A Pod Security level that allows `Unconfined`.** A namespace that
   *enforces* `restricted` or `baseline` refuses the cell classes' pods. A new
   project has no `enforce` label (OpenShift's label synchronisation sets only
   `audit` and `warn`, and raises them itself once the cells account may use
   the SCC), so this concerns projects that set one, as
   [`examples/rosa`](examples/rosa) does. The SCCs still decide what each pod
   may do; Pod Security `privileged` only stops the namespace from refusing
   what the SCC allowed. The chart does not read the namespace, so it cannot
   check this: the install succeeds, the cell classes' rollout waits, and the
   events of their ReplicaSet (`oc describe rs`) say `violates PodSecurity
   "restricted:latest": seccompProfile`. Check the label before the install
   (the commands below).

With `nested-container`:

```sh
oc get scc nested-container            # 1. the SCC exists (OpenShift 4.20+)
# 2. whoever installs may use it: a cluster administrator, or
oc adm policy add-scc-to-user nested-container <installing user> -n <namespace>
# 3. the namespace does not enforce Pod Security `restricted` or `baseline`
oc get namespace <namespace> -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}'
oc label namespace <namespace> pod-security.kubernetes.io/enforce=privileged --overwrite   # only if it printed restricted or baseline
```

With `custom-scc` (`cells.mode: custom-scc` in your values):

```sh
oc apply -f scc/butterfly-cells.yaml   # 1. the SCC, once per cluster
# 2. whoever installs may use it, in this namespace only
oc create role butterfly-cells-scc -n <namespace> --verb=use \
  --resource=securitycontextconstraints.security.openshift.io --resource-name=butterfly-cells
oc create rolebinding butterfly-cells-scc -n <namespace> --role=butterfly-cells-scc --user=<installing user>
# 3. the namespace allows an unconfined seccomp profile
oc label namespace <namespace> pod-security.kubernetes.io/enforce=privileged --overwrite
```

To check a running release: every cell class logs `cell support: ok=True`
at start, `oc exec deploy/<release>-worker-scheduler -c worker -- python
manage.py bolt cell-probe` prints `cell: yes`, and the SCC column of
[Operations](#operations) shows the cells SCC on the cell classes only.

### The writable HOME

The current image has `HOME=/`, which an arbitrary UID cannot write. Gunicorn
writes its control socket there, and git its configuration. Until the image
sets a writable HOME itself, `writableHome` mounts an `emptyDir` and points
`HOME` at it. It does no harm once the image is fixed, and a read-only root
needs it.

### Read-only root filesystem

With `readOnlyRootFilesystem: true` (the default) no container can write to
its image. Everything Butterfly writes goes to a volume of its pod, deleted
with it:

| Path | Who writes it | Volume |
|---|---|---|
| `$HOME` (`writableHome.path`) | gunicorn's control socket, git's configuration, caches | emptyDir, 1 GiB |
| `/tmp` | temporary files, the entrypoint's role file, the Python environments of agent tools, the cells' temporary files | emptyDir: 1 GiB on the server and the migrate Job, `scratch.tmp` (10 GiB) on each worker class |
| `/data`, `/var/lib/datafold` (workers) | diff spill, DuckDB, repository checkouts, agent environments and the images built for them | the class's scratch (`scratch.type`) |

The emptyDirs are on the node's disk, not in memory: a memory-backed one
would count against the memory limit that the app sizes its work from.
Cells still work: bubblewrap builds each cell in a mount namespace of its
own and needs nothing writable on the worker's root.

Set `readOnlyRootFilesystem: false` to give every container a writable root
again (and drop the `/tmp` volume). It needs `writableHome.enabled`.

## Ingress and TLS

`expose.type: route` (the default) makes a Route with edge termination. The
router serves its default certificate, which covers
`*.<apps domain>`, unless you give `expose.route.externalCertificateSecret`
(a `kubernetes.io/tls` Secret, OpenShift 4.16 or newer).

`expose.route.timeout` sets `haproxy.router.openshift.io/timeout` to 900 s,
as the ALB idle timeout in the AWS module. The router's default, 30 s, is
shorter than some Butterfly requests.

`butterfly.forwardedAllowIps` must list the addresses the router connects
from, or the app sees the wrong client address and scheme. With routers on
the pod network (the default `LoadBalancerService` and `NodePortService`
strategies), that is the cluster network:

```sh
oc get network.config cluster -o jsonpath='{.spec.clusterNetwork[*].cidr}'
```

With `HostNetwork` routers, it is the node network.

`expose.type: ingress` makes an Ingress instead, for clusters where Routes are
not allowed; OpenShift turns it into a Route.

## Storage

The server keeps no state. The workers spill large diffs, DuckDB files and
repository checkouts to `/data` and `/var/lib/datafold`, and with a
read-only root write temporary files to `/tmp`, an emptyDir of `scratch.tmp`
([Read-only root filesystem](#read-only-root-filesystem)). Both are per pod and
are deleted with the pod: nothing on them outlives the work that wrote it,
and a replacement pod starts clean.

`scratch.type: ephemeral` (the default) gives each pod generic ephemeral
volumes: a PVC that is created with the pod and deleted with it, from
`scratch.storageClassName` (empty: the default StorageClass).
`scratch.type: emptyDir` uses the node's disk instead, capped at the same
sizes.

## Logs and telemetry

Every role writes one JSON object per line to stdout. The cluster's log
collector picks them up with no setting in the chart.

OTLP export of logs, metrics and traces happens only with `otel.endpoint`
(usually a collector in the cluster), configured by the standard `OTEL_*`
variables. `otel.env` sets any other variable, for example
`OTEL_TRACES_EXPORTER: none`.

## Operations

```sh
oc get pods -l app.kubernetes.io/instance=<release>
oc logs job/<release>-migrate                 # the last migration (hook: false: oc get jobs -l app.kubernetes.io/component=migrate)
oc logs deploy/<release>-server -f
oc logs -l app.kubernetes.io/component=worker-diffs -f
oc get pods -o custom-columns=NAME:.metadata.name,SCC:.metadata.annotations.openshift\.io/scc
```

**Upgrade.** Change `image.tag` (or `image.digest`) and upgrade. The migrate
hook runs first; if it fails, nothing else changes and `helm upgrade` fails.
A release installed from a chart before cells has no `cells` in its stored
values, which `--reuse-values` keeps: upgrade it once with
`--reset-then-reuse-values`, or with your values file.

**Rollback.** `helm rollback` returns the Deployments, the cells Role and
the cells ServiceAccount to the earlier revision; the SCC itself is the
administrator's and stays. It runs no upgrade hook, so the `<release>-scc` Role
(a hook, for the migrate Job) keeps the SCC of the latest upgrade: after
changing `scc.name`, check it with `oc get role <release>-scc -o yaml`.

**Without Helm** (`butterfly.migrate.hook: false`), an upgrade is a new
render applied the same way. A rollback is the earlier render applied again,
which makes the earlier image's Job: never roll an older image onto a
database that a newer one migrated. To uninstall, `oc delete -f
butterfly.yaml`, then the earlier migrate Jobs.

**Uninstall.** `helm uninstall` removes everything except the hook resources
(the migrate Job and ServiceAccount, and with `scc.name` the Role and the
migrate RoleBinding); delete those with
`oc delete job,sa,role,rolebinding -l app.kubernetes.io/instance=<release>`.
The database and the Secret are yours and stay.

## Not supported yet

- Burst workers (KEDA ScaledJobs and the pool controller).
- An OpenTelemetry collector run by the chart; point `otel.endpoint` at yours.

## Development

```sh
helm lint . -f examples/minimal/values.yaml
helm unittest .                                    # tests/*_test.yaml
helm template t . -f examples/minimal/values.yaml | kubeconform -strict -ignore-missing-schemas -summary
(cd examples/rosa && terraform fmt -check && terraform init -backend=false && terraform validate)
```

`helm unittest` is the [helm-unittest](https://github.com/helm-unittest/helm-unittest)
plugin.

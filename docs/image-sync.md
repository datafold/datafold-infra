# Keep Butterfly up to date: the image sync job

Datafold publishes a new Butterfly build for each change. A deployment that you
make with these modules runs the image that `registry_config` names. You must
have a process that copies each new build into your registry. This process must
also move the deployment to the new build.

Each module has the configuration `examples/image-sync` for this process. It is
a small scheduled job in your cloud.

| Module | Example | Job | Schedule |
|---|---|---|---|
| `terraform/gcp/cloud-run` | [`examples/image-sync`](../terraform/gcp/cloud-run/examples/image-sync) | Cloud Run job | Cloud Scheduler |
| `terraform/aws/ecs-fargate` | [`examples/image-sync`](../terraform/aws/ecs-fargate/examples/image-sync) | CodeBuild project (no VPC) | EventBridge Scheduler |
| `terraform/azure/container-apps` | [`examples/image-sync`](../terraform/azure/container-apps/examples/image-sync) | Container Apps job | The cron trigger of the job |

Each example creates these items:

- The registry.
- A secret for the Datafold pull key.
- The job and its schedule.
- An identity for the job. The identity has only the permissions that the job
  needs.

The job runs `sync.sh`, which is in the same directory as the Terraform files.
The script uses the CLI of the cloud and
[crane](https://github.com/google/go-containerregistry/tree/main/cmd/crane).
Crane copies images from one registry to a different registry. It does not use
a Docker daemon.

## Why the job copies the image

Each platform can pull the Datafold image directly:

| Platform | Registries that it can pull from |
|---|---|
| Cloud Run | Artifact Registry in all projects. Use IAM on the Cloud Run service agent. No key is necessary. Docker Hub. Cloud Run cannot pull from a different registry that uses a username and a password. |
| ECS on Fargate | ECR, with the execution role. A registry with `repositoryCredentials` (a username and a password in Secrets Manager). The module does not set `repositoryCredentials`. |
| Container Apps | ACR, with the managed identity. A registry with a username and a password. |

But a copy in a registry that you own is a better default, for these reasons:

- **You scan the image before it runs.** The image is in your registry before
  a service runs it. ECR scan on push, Microsoft Defender for Containers,
  Artifact Analysis or your scanner can examine it there.
- **A restart does not need Datafold.** The platform pulls from your registry
  when it adds a replica, replaces a replica or starts a new revision. It does
  not pull across clouds with a key.
- **The pull can use a private route.** Your registry is in your cloud. The
  platform can pull from it on a private route in the cloud, for example an ECR
  VPC endpoint or an ACR private endpoint. The modules do not create these
  endpoints. With a private route, the deployment does not need an egress route
  to the Datafold registry. This decreases the number of egress routes.
- **The image is the same.** The copy keeps the digest. You can compare it with
  the digest that Datafold published.

## How the job finds the newest build

Datafold tags each build `<yyyymmdd-HHMMSS>-<sha10>`. Datafold also writes this
tag into the `org.opencontainers.image.version` label of the image. Datafold
moves the tag `master` to a build only after the build starts and passes its
smoke test. Because of this, the build that `master` names is published and can run.

The job reads the image config of `master`. The image config is a manifest and
one small blob. The job does not read the layers. The job gets the version
label from the image config. Then it compares this label with the label of the
image that has the tag `current` in your registry. The tags sort by time when
you sort them as strings. Because of this, a string comparison finds the newer build.

The job does not copy the builds between the build that runs and the newest
build. The migration of the newest build upgrades the schema through all the
earlier revisions.

The variable `follow_tag` sets the tag that the job follows. The default is
`master`. If Datafold publishes a release channel, change only this variable to
use it.

## One run

The job does these steps in this sequence:

1. The job gets two values:
   - `newest`: the version label of `<source>:master`.
   - `running`: the version label of `<yours>:current`.

   If the image at `current` is not a Datafold build, the job stops. It does
   not change that image.
2. If `newest` is not newer than `running`, the job stops. The deployment is up
   to date. This step takes some seconds and copies nothing.
3. The job copies `newest` with its own tag. It copies only the layers that are
   not in your registry.
4. If `current` does not exist, the job sets `current` to `newest`. Then it
   stops. This is the first delivery.
5. If `deploy = false`, the job stops. The build is in your registry, but the
   deployment does not change.
6. If the job cannot find a Butterfly deployment, it stops.
7. The job runs `<name>-migrate` on `newest`. If the migration fails, the job
   stops. A lock also causes a failure. The job changes nothing more. The next
   run tries again. The migration runs with the migrate job's own command and
   environment, and only the image changes. On Container Apps, the job first
   sets the image in the migrate job's template, because an image override on
   a start removes the command and the environment. Then the job makes sure
   that the run used that template. If the migration fails, the template goes
   back to the running build.
8. The job sets `current` to `newest`. Then it deploys `newest` to all the
   Butterfly services, workers and jobs. If a deployment fails, the run fails.
   Refer to [When a run fails](#when-a-run-fails).

Only one run can occur at a time. The job does not retry during a run. The next
scheduled run is the retry. A run that deploys takes as long as the migration
and the deployments together. Each job has a limit of one hour.

## `current`: the tag that sets the version

Terraform does not set a build for the deployment. The deployment runs the
build that `current` names in your registry. The job moves `current` after the
migration is successful.

- **Cloud Run and ECS:** The Butterfly configuration sets
  `registry_config.tag = "current"`. Both platforms change a tag into a digest
  when they create a revision or a deployment. Because of this, nothing changes when
  `current` moves. The deployment changes only when the job deploys:
  - On Cloud Run, the job creates a new revision with the same spec
    (`forceNewRevision`). The job sets the Cloud Run jobs to the build. Then it
    sets them back to `current`.
  - On ECS, the job forces a new deployment of each service.

  Terraform does not see a change.
- **Container Apps:** Container Apps can use a cached image again if the tag
  does not change. Because of this, on Azure, Butterfly runs the tag of the build. The job
  writes this tag into the resource tag `butterfly-version` of the registry.
  The Butterfly configuration reads that tag with
  `data "azurerm_container_registry"`. The job moves the apps and jobs to the
  same image that Terraform calculates. Because of this, Terraform does not see a change
  on Azure.

## Set up the job

The image must be in your registry before the first Butterfly apply. The job
can deploy only to a deployment that exists. Do these steps in this sequence:

1. Apply `examples/image-sync` with `deploy = false`.
2. Store the Datafold pull key with `commands.set_source_key`.
3. Run the job one time with `commands.run`. The job copies the newest build
   and creates `current`. This is the first delivery.
4. Deploy Butterfly with the `registry_config` output of the example. Follow
   the module README.
5. Set `deploy = true`.
6. Apply the example again. This step gives the job its deploy permissions. The
   job deploys from the next run.

## Operate the job

### Run the job and see the result

- To start a run now, use `commands.run`.
- To see the result of a run, use `commands.logs`.

### Keep the deployment on its build

1. Set `deploy = false`.
2. Apply the example.

The job continues to copy new builds, and your scanner continues to examine
them. The job does not change the deployment.

### Go back to an earlier build

You can go back to an earlier build only if no migration occurred after that
build. The earlier build cannot start with a newer schema. If a migration
occurred, do not go back. Use a newer build that corrects the problem.

1. Keep the deployment on its build (refer to the procedure above).
2. Set `current` to the earlier build. On Container Apps, set the resource tag
   `butterfly-version` of the registry to the earlier build.
3. Deploy the services again with the `commands` output of the module.

### Apply configuration changes first

The job changes only images. It does not change the configuration. A new build
can need an item that the previous build did not need. Examples are a new
queue, a new setting or a new module version. The job deploys this build with
the old configuration.

- Apply the module change before Datafold publishes that build.
- If you cannot do this, keep the deployment on its build.

### Do not apply during a deployment

CAUTION: Do not apply the Butterfly configuration while a run deploys. Two
deployments at the same time are difficult to examine. On Cloud Run and ECS,
this does not cause damage, because Terraform does not change the image. If you
are not sure, keep the deployment on its build first.

## When a run fails

| Problem | Result | Action |
|---|---|---|
| The pull key is the placeholder. | The run fails before the first step. | Run `commands.set_source_key`. |
| The job cannot get access to the Datafold registry or to your registry. Or the key does not have access. | The run fails. Nothing changes. | Correct the access. The next run continues. |
| `master` does not have a version label. | The run fails. Nothing changes. | Tell Datafold. |
| The migration fails, or it waits for a lock. | The run fails. `current` does not change. | Read the log of the migrate job. The next run tries the newest build again. |
| A deployment fails after the migration. | The run fails. `current` is already on the new build. | Do not go back to the old build, because the schema changed. Correct the cause. Then deploy the services that do not have the new build again. Use the deploy commands of the module. On Container Apps, apply the Butterfly configuration. The next run shows "up to date". It does not try the deployment again. |

The cloud console shows a failed run as a failed execution or a failed build.
Use the tools of your cloud to send an alert when a run fails:

- GCP: a Cloud Monitoring alert on failed Cloud Run job executions.
- AWS: an EventBridge rule on the CodeBuild build state `FAILED`.
- Azure: an Azure Monitor alert on failed Container Apps job executions.

## Permissions of the job

| Cloud | Always | With `deploy = true` |
|---|---|---|
| GCP | Write to the repository. Read the pull key. | `roles/run.developer` on the project. Act as `<name>-run`. |
| AWS | Push to the repository. Read the pull key. | List and update the services of the cluster. Run `<name>-migrate`: the job registers a one-off revision of the task definition and deregisters it immediately. Pass the module's task roles (execution, task, and the collector's). |
| Azure | Push to the registry and tag it. Read the pull key. | Contributor on the Butterfly resource group. |

## Limits

- **The job does not delete old builds.** Add a retention policy to your
  registry. Use an ECR lifecycle policy, an Artifact Registry cleanup policy,
  or `acr purge` on Azure. Keep the build that `current` names. Also keep some
  earlier builds, because you can need them to go back.
- **The job does not support a keyless pull on GCP.** With a keyless pull,
  Datafold gives the service account of the job read access, and does not give
  you a key. To use a keyless pull, change the source login in `sync.sh`.

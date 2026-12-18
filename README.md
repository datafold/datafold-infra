# datafold-infra

Infrastructure code, examples and documentation for deploying **Datafold Butterfly**
on each cloud's managed container platform with its managed PostgreSQL.

Butterfly is one container image that runs in three roles: a web **server**, a
**worker** (DBOS durable workflows) and a one-shot **migrate** job, all against one
PostgreSQL database. The modules here build everything around that: network and
egress, the database, secrets, the container platform, TLS and the load balancer.

## Modules

| Cloud | Platform | Database | Module | Latest version |
|---|---|---|---|---|
| Google Cloud | Cloud Run (service + worker pool) | Cloud SQL for PostgreSQL | [`terraform/gcp/cloud-run`](terraform/gcp/cloud-run) | see [tags](https://github.com/datafold/datafold-infra/tags) |
| AWS | ECS on Fargate + ALB | RDS for PostgreSQL | [`terraform/aws/ecs-fargate`](terraform/aws/ecs-fargate) | see [tags](https://github.com/datafold/datafold-infra/tags) |
| Azure | Azure Container Apps | Azure Database for PostgreSQL Flexible Server | [`terraform/azure/container-apps`](terraform/azure/container-apps) | see [tags](https://github.com/datafold/datafold-infra/tags) |
| OpenShift (any cloud or on premises) | OpenShift 4.14+, a Helm chart | Yours (managed PostgreSQL) | [`helm/openshift/butterfly`](helm/openshift/butterfly) | see [tags](https://github.com/datafold/datafold-infra/tags) |

Each module has a README (what it deploys, the deployment flow, inputs and
outputs, day-2 operations) and an `examples/` directory with a minimal and a more
complete configuration. The `examples/` directory also has `image-sync`. This
example keeps the deployment on the newest build (refer to the next section).

All modules default to a **single availability zone**: one database instance
without a standby, and compute in one zone where the platform lets you choose
(Cloud Run is always regional). That's simpler and cheaper, but not
zone-resilient. Each module README has an "Availability" section with the
settings for a multi-zone setup, and each `examples/complete` uses them.

## Quick start

```hcl
module "butterfly" {
  source = "git::https://github.com/datafold/datafold-infra.git//terraform/gcp/cloud-run?ref=terraform-gcp-cloud-run-v0.1.0"

  # see terraform/gcp/cloud-run/examples/minimal
}
```

Start from the module's `examples/minimal`, copy `terraform.tfvars.example` to
`terraform.tfvars`, fill in your values and follow the deployment flow in the
module README. The modules will also be published to the Terraform Registry; see
[docs/releasing.md](docs/releasing.md).

## Keeping Butterfly up to date

Datafold publishes a new Butterfly build for each change. Run the image from a
registry that you own. To keep the image up to date, use the configuration
`examples/image-sync` of the module.

This configuration creates a scheduled job in your cloud. By default, the job
runs every two hours. The job copies each new build into your registry, where
your scanner can examine it. Then the job runs the migration and deploys the
new build.

Set up the job before the first deployment, because the image must be in your
registry first. For how the job works and how to operate it, refer to
[docs/image-sync.md](docs/image-sync.md).

## Repository layout

```
<tool>/<cloud>/<product>/      one deployable unit, versioned on its own
  terraform/gcp/cloud-run/
  terraform/aws/ecs-fargate/
  terraform/azure/container-apps/
  helm/openshift/butterfly/      a Helm chart; "openshift" stands where the cloud is
docs/                          cross-cutting documentation
.github/workflows/             one check workflow per module, release, PR title
```

Terraform is the default tool. Other tools get their own top-level directory
with the same `<cloud>/<product>` structure underneath (for example
`cloudformation/aws/...` or `deployment-manager/gcp/...`). The OpenShift chart
is not tied to a cloud: the platform takes the cloud's place
(`helm/openshift/butterfly`).

This repository holds reusable, public building blocks only. Datafold's own
environments, their state, credentials and operational scripts live elsewhere and
consume these modules like any other user.

## Versioning

Every module is released on its own with semantic versioning, from conventional
commit PR titles, by release-please. Tags look like
`terraform-gcp-cloud-run-v1.2.3`; each module has its own `CHANGELOG.md`.
Details in [docs/releasing.md](docs/releasing.md).

## Contributing

Datafold develops this code. If you use it and find a problem or need a change,
open an issue: pull requests from outside Datafold are not accepted. The rules
below are for Datafold engineers.

- PR titles follow [conventional commits](https://www.conventionalcommits.org/)
  (`feat:`, `fix:`, `docs:` …); PRs are squash-merged.
- Run `terraform fmt -recursive` and `terraform validate` in the module and its
  examples before opening a PR; CI runs the same plus `tflint`.

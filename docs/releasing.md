# Versioning and releasing

Every deployable unit in this repo (today: one Terraform module per cloud product,
and one Helm chart)
is versioned **independently** with semantic versioning, driven by
[conventional commits](https://www.conventionalcommits.org/) and
[release-please](https://github.com/googleapis/release-please) in manifest mode.

| Module | Component / tag prefix | Changelog |
|---|---|---|
| `terraform/gcp/cloud-run` | `terraform-gcp-cloud-run-vX.Y.Z` | `terraform/gcp/cloud-run/CHANGELOG.md` |
| `terraform/aws/ecs-fargate` | `terraform-aws-ecs-fargate-vX.Y.Z` | `terraform/aws/ecs-fargate/CHANGELOG.md` |
| `terraform/azure/container-apps` | `terraform-azure-container-apps-vX.Y.Z` | `terraform/azure/container-apps/CHANGELOG.md` |
| `helm/openshift/butterfly` | `helm-openshift-butterfly-vX.Y.Z` | `helm/openshift/butterfly/CHANGELOG.md` |

The chart uses release-please's `helm` release type: a release also sets
`version` in its `Chart.yaml`.

The source of truth for versions is `.release-please-manifest.json`; the module list
is `release-please-config.json`.

## How a change becomes a release

1. Open a PR. Its title must be a conventional commit
   (`.github/workflows/pr-title.yml` enforces it), e.g.
   `feat(gcp-cloud-run): Add a Cloud Armor policy option`.
2. Squash-merge it. The PR title is now the commit on `main`.
3. `.github/workflows/release.yml` runs release-please. For every module whose
   directory the commit touched, it opens or updates a release PR
   (`chore(main): release terraform-gcp-cloud-run 0.2.0`) with the version bump and
   changelog entry. Commits that touch several modules bump each of them.
4. Merge the release PR when you want to ship. release-please tags the module
   (`terraform-gcp-cloud-run-v0.2.0`) and creates a GitHub release with the notes.

| Commit type | Bump (≥ 1.0) | Bump (< 1.0) |
|---|---|---|
| `fix:` | patch | patch |
| `feat:` | minor | minor |
| `feat!:` / `BREAKING CHANGE:` footer | major | minor |
| `docs:` `ci:` `chore:` `refactor:` `test:` … | none | none |

Only `feat`, `fix`, `perf` and `revert` (and breaking changes) cut a release, as in the
operator repo; the other types are hidden from the changelog. To force a specific version, add `Release-As: 1.0.0` to the commit body.

## Consuming a released module

Until the registry mirrors exist (below), reference a tag with a Git source:

```hcl
module "butterfly" {
  source = "git::https://github.com/datafold/datafold-infra.git//terraform/gcp/cloud-run?ref=terraform-gcp-cloud-run-v0.1.0"
  # ...
}
```

## Publishing to the Terraform Registry (planned)

The public Terraform Registry only publishes a module that sits at the **root** of a
GitHub repository named `terraform-<PROVIDER>-<NAME>`, versioned by plain `vX.Y.Z`
tags. It cannot publish from a subdirectory of a monorepo. The plan follows the same
pattern Datafold uses for Helm charts (developed in one repo, published into another):

| Module | Mirror repository | Registry address |
|---|---|---|
| `terraform/gcp/cloud-run` | `datafold/terraform-google-butterfly-cloud-run` | `datafold/butterfly-cloud-run/google` |
| `terraform/aws/ecs-fargate` | `datafold/terraform-aws-butterfly-ecs-fargate` | `datafold/butterfly-ecs-fargate/aws` |
| `terraform/azure/container-apps` | `datafold/terraform-azurerm-butterfly-container-apps` | `datafold/butterfly-container-apps/azurerm` |

To wire it up:

1. Create the three (empty, public) mirror repositories and sign in to
   registry.terraform.io with the `datafold` GitHub org to publish each one once.
2. Add a `publish` job to `release.yml` that runs when `releases_created` is true and
   fans out over `paths_released`: `git subtree split --prefix <path>` (or a plain
   copy of the directory), push it to the mirror's `main`, and tag it `v<version>`.
   The registry picks up new tags by webhook.
3. Give the job a fine-grained token with Contents read/write on the mirror repos only.
4. Switch the README usage examples to the registry source and version constraint.

The mirror repos are read-only: PRs go to this repository.

## Adding a new module or tool

1. Create it under `<tool>/<cloud>/<product>/` (e.g. `cloudformation/aws/ecs-fargate`).
2. Add it to `release-please-config.json` (`packages` → path → `component`, named
   `<tool>-<cloud>-<product>`) and to `.release-please-manifest.json` at `0.0.0`.
   Set `release-type` per package if it is not a Terraform module (`simple` works for
   anything that just needs tags and a changelog).
3. Add a check workflow for it (for Terraform, copy one of the
   `terraform-<cloud>-<product>.yml` callers and change the paths).
4. Add it to the tables in the root `README.md` and in this file.

## Repository settings this relies on

- Squash merging only, with "Default to pull request title" as the commit message.
- "Allow GitHub Actions to create and approve pull requests" enabled (release PRs),
  or a `RELEASE_PLEASE_TOKEN` secret. With the default `GITHUB_TOKEN`, workflows don't
  run on the release PRs that release-please opens.
- If module checks are made required status checks: they are path-filtered, so mark
  them required only together with a rule that tolerates skipped workflows, or they
  block unrelated PRs.

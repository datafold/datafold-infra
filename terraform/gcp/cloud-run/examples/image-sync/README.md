# Image sync example: Butterfly on Cloud Run

This example creates a Cloud Run job. Cloud Scheduler starts the job every two
hours. The job copies the newest Datafold build into an Artifact Registry
repository in your project. If `deploy = true`, the job also moves the
Butterfly deployment to the new build. It runs the migrate job first. Then it
deploys each job, service and worker pool.

For how the job decides and what to do when a run fails, refer to
[`docs/image-sync.md`](../../../../../docs/image-sync.md).

| Resource | Function |
|---|---|
| Artifact Registry repository `<butterfly_name>` | Keeps the images, with one tag for each build and the tag `current`. `current` names the build that the deployment runs. |
| Secret `<butterfly_name>-image-sync-source-key` | Keeps the Datafold pull key. It contains the placeholder `REPLACE_ME` until you store the key. |
| Service account `<butterfly_name>-sync` | Writes to the repository and reads the key. If `deploy = true`, it also has `roles/run.developer` and can act as `<butterfly_name>-run` of the module. |
| Cloud Run job `<butterfly_name>-image-sync` | Runs [`sync.sh`](sync.sh) with gcloud and crane, for a maximum of one hour. It does not retry. |
| Cloud Scheduler job `<butterfly_name>-image-sync` | Starts the Cloud Run job on `schedule`. The default is `7 */2 * * *`, in UTC. |

Use the same `project_id`, `region` and `butterfly_name` as in the Butterfly
configuration. The job uses these values to find the deployment.

## Set up the job

```sh
cp terraform.tfvars.example terraform.tfvars   # Set the project, the region and the Datafold image path
terraform init
terraform apply                                # deploy = false

# Store the Datafold key (a service account JSON key file).
# Get the command, write the file path in it, then run it.
terraform output -json commands | jq -r .set_source_key

# First delivery: copy the newest build and create `current`
terraform output -json commands | jq -r .run | sh
terraform output registry_config
```

In the Butterfly configuration, set the tag to `current`:

```hcl
module "butterfly" {
  # ...
  registry_config = {
    repository_url = "us-central1-docker.pkg.dev/my-project/butterfly/butterfly"
    tag            = "current"
  }
}
```

1. Deploy Butterfly. Follow the flow in the module README.
2. Set `deploy = true` in this example.
3. Run `terraform apply`. The job deploys new builds from the next run.

## Inputs

| Name | Default | Description |
|---|---|---|
| `project_id` | required | The project of the Butterfly deployment |
| `region` | `us-central1` | The region of the Butterfly deployment |
| `butterfly_name` | `butterfly` | The `name` of the module |
| `source_image` | required | The Datafold image path, without a tag |
| `follow_tag` | `master` | The source tag. Its version label names the newest build. |
| `schedule` | `7 */2 * * *` | The cron expression, in UTC |
| `deploy` | `false` | If `true`, the job copies, migrates and deploys. If `false`, the job only copies. |

## Outputs

| Name | Description |
|---|---|
| `registry_config` | `repository_url` and `tag = "current"` for the Butterfly module |
| `service_account` | The service account of the job |
| `commands` | `set_source_key`, `run`, `logs`, `executions`, `images` |

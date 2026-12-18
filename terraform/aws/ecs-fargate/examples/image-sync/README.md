# Image sync example: Butterfly on ECS Fargate

This example creates a CodeBuild project. EventBridge Scheduler starts the
project every two hours. The project copies the newest Datafold build into an
ECR repository. If `deploy = true`, the project also moves the Butterfly
deployment to the new build. It runs the migrate task first. Then it starts a
new deployment of each service in the cluster.

For how the job decides and what to do when a run fails, refer to
[`docs/image-sync.md`](../../../../../docs/image-sync.md).

| Resource | Function |
|---|---|
| ECR repository `<butterfly_name>` | Keeps the images. ECR scans each image on push. Each build has its own immutable tag. Only `current` moves (`IMMUTABLE_WITH_EXCLUSION`). |
| Secret `<butterfly_name>-image-sync/source-key` | Keeps the Datafold pull key. It contains the placeholder `REPLACE_ME` until you store the key. |
| IAM role `<butterfly_name>-image-sync` | Pushes to the repository and reads the key. If `deploy = true`, it can also update the services of the cluster, run the migrate task and pass the module's task roles (execution, task, and the collector's with `otel_config.collector`). |
| CodeBuild project `<butterfly_name>-image-sync` | Runs [`sync.sh`](sync.sh) with the AWS CLI and crane. Only one build runs at a time, for a maximum of one hour. The project does not use a VPC. |
| EventBridge schedule `<butterfly_name>-image-sync` | Starts the project on `schedule`. The default is `cron(7 */2 * * ? *)`, in UTC. |

Use the same `region` and `butterfly_name` as in the Butterfly configuration.
The job uses this name to find the cluster.

## Set up the job

```sh
cp terraform.tfvars.example terraform.tfvars   # Set the region and the Datafold image path
terraform init
terraform apply                                # deploy = false

# Store the Datafold key (a service account JSON key file).
# Get the command, write the file path in it, then run it.
terraform output -json commands | jq -r .set_source_key

# First delivery: copy the newest build and create `current`
terraform output -json commands | jq -r .run | sh
terraform output -json commands | jq -r .logs | sh
terraform output registry_config
```

In the Butterfly configuration, set the tag to `current`:

```hcl
module "butterfly" {
  # ...
  registry_config = {
    repository_url = "123456789012.dkr.ecr.us-east-1.amazonaws.com/butterfly"
    tag            = "current"
  }
}
```

1. Deploy Butterfly. Follow the flow in the module README.
2. Set `deploy = true` in this example.
3. Run `terraform apply`. The job deploys new builds from the next run.

ECS changes `current` into a digest when a deployment starts. Because of this, the
services keep their build until the job forces a new deployment. Terraform does
not see a change.

## Inputs

| Name | Default | Description |
|---|---|---|
| `region` | required | The region of the Butterfly deployment |
| `butterfly_name` | `butterfly` | The `name` of the module. The cluster has the same name. |
| `source_image` | required | The Datafold image path, without a tag |
| `follow_tag` | `master` | The source tag. Its version label names the newest build. |
| `schedule` | `cron(7 */2 * * ? *)` | The EventBridge Scheduler expression, in UTC |
| `deploy` | `false` | If `true`, the job copies, migrates and deploys. If `false`, the job only copies. |

## Outputs

| Name | Description |
|---|---|
| `registry_config` | `repository_url` and `tag = "current"` for the Butterfly module |
| `role_arn` | The role of the job |
| `commands` | `set_source_key`, `run`, `logs`, `builds`, `images` |

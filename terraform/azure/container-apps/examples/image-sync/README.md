# Image sync example: Butterfly on Azure Container Apps

This example creates a Container Apps job with a cron trigger. The job starts
every two hours. It copies the newest Datafold build into an Azure Container
Registry. If `deploy = true`, the job also moves the Butterfly deployment to
the new build. It runs the migrate job first. Then it moves each Butterfly job
and app.

For how the job decides and what to do when a run fails, refer to
[`docs/image-sync.md`](../../../../../docs/image-sync.md).

| Resource | Function |
|---|---|
| Resource group `<butterfly_name>-image-sync-rg` | Contains all the resources below. |
| Container registry `<butterfly_name><suffix>` | Keeps the images, with one tag for each build and the tag `current`. Its resource tag `butterfly-version` names the build that the deployment runs. |
| Key Vault and secret `source-key` | Keeps the Datafold pull key. It contains the placeholder `REPLACE_ME` until you store the key. |
| Identity `<butterfly_name>-image-sync-id` | Has `AcrPush`, `Reader` and `Tag Contributor` on the registry, and `Key Vault Secrets User` on the key. If `deploy = true`, it also has Contributor on the Butterfly resource group. |
| Log Analytics workspace, Container Apps environment | The job runs and writes its logs here. They do not use a VNet. When the job does not run, only the logs cost money. |
| Container Apps job `<butterfly_name>-image-sync` | Runs [`sync.sh`](sync.sh) with the Azure CLI and crane on `schedule`. The default is `7 */2 * * *`, in UTC. Only one execution runs at a time, for a maximum of one hour. |

Use the same `subscription_id`, `butterfly_name` and resource group as in the
Butterfly configuration. The job uses these values to find the deployment.

## Set up the job

```sh
cp terraform.tfvars.example terraform.tfvars   # Set the subscription, the location and the Datafold image path
terraform init
terraform apply                                # deploy = false

# Store the Datafold key (a service account JSON key file).
# Get the command, write the file path in it, then run it.
terraform output -json commands | jq -r .set_source_key

# First delivery: copy the newest build, create `current` and the registry tag `butterfly-version`
terraform output -json commands | jq -r .run | sh
terraform output -json commands | jq -r .executions | sh
terraform output registry
```

Container Apps can use a cached image again if a tag does not change. Thus,
Butterfly runs the tag of the build. The Butterfly configuration reads this tag
from the registry:

```hcl
data "azurerm_container_registry" "butterfly" {
  name                = "butterflyab12cd" # outputs.registry.name
  resource_group_name = "butterfly-image-sync-rg"
}

module "butterfly" {
  # ...
  registry_config = {
    login_server = data.azurerm_container_registry.butterfly.login_server
    repository   = "butterfly"
    tag          = data.azurerm_container_registry.butterfly.tags["butterfly-version"]
    acr_id       = data.azurerm_container_registry.butterfly.id
  }
}
```

1. Deploy Butterfly. Follow the flow in the module README.
2. Set `deploy = true` in this example.
3. Run `terraform apply`. The job deploys new builds from the next run.

The job moves the apps and jobs to the image that Terraform calculates from the
tag. Because of this, Terraform does not see a change. If a deployment fails, apply the
Butterfly configuration. The apply moves the apps and jobs that do not have the
new image.

## Inputs

| Name | Default | Description |
|---|---|---|
| `subscription_id` | required | The subscription of the Butterfly deployment |
| `location` | `eastus2` | The region |
| `butterfly_name` | `butterfly` | The `name` of the module |
| `butterfly_resource_group_name` | `<butterfly_name>-rg` | The Butterfly resource group. Set it only if it is not the default of the module. |
| `source_image` | required | The Datafold image path, without a tag |
| `follow_tag` | `master` | The source tag. Its version label names the newest build. |
| `schedule` | `7 */2 * * *` | The cron expression, in UTC |
| `deploy` | `false` | If `true`, the job copies, migrates and deploys. If `false`, the job only copies. |

## Outputs

| Name | Description |
|---|---|
| `registry` | `name`, `resource_group_name`, `login_server`, `repository` and `id` for the Butterfly configuration |
| `identity` | The identity of the job |
| `commands` | `set_source_key`, `run`, `executions`, `logs`, `version`, `images`, each with `--subscription` |

# Minimal example — Butterfly on Azure Container Apps

Every module default: Consumption profile, Burstable PostgreSQL 17, NAT
gateway, platform-managed certificate for the hostname, admin panel off.

```sh
cp terraform.tfvars.example terraform.tfvars   # fill in the values
terraform init
terraform apply                                # phase 1: create_services = false
$(terraform output -json commands | jq -r .migrate_start)
# wait until `migrate_status` shows Succeeded, then create_services = true
terraform apply                                # phase 2: server + workers
terraform output dns_records                   # create these in your zone
# custom_domain_enabled = true once they resolve
terraform apply                                # phase 3: custom domain
```

See the [module README](../../README.md) for details.

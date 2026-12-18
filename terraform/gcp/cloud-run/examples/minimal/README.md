# Minimal example: Butterfly on Cloud Run

Smallest working configuration: module defaults everywhere, a
Google-managed certificate, the three default worker pools, zonal Cloud SQL.

```sh
cp terraform.tfvars.example terraform.tfvars   # fill in project, hostname, image
terraform init
terraform apply                                 # phase 1: create_services = false
terraform output -json commands | jq -r .migrate | sh
# set create_services = true in terraform.tfvars
terraform apply                                 # phase 2: server + workers
terraform output dns_records                    # create the A record in your DNS
```

The certificate goes ACTIVE 15–60 minutes after the A record resolves. See
the [module README](../../README.md) for the full flow.

# Existing-network example — Butterfly on Azure Container Apps

Butterfly inside a VNet that someone else owns. The module creates and
changes nothing in that network: no VNet, subnet, NAT gateway, route table,
NSG, DNS zone or VNet link. The Container Apps environment is internal (a
private IP in the `aca` subnet), and the network owner's load balancer
(Application Gateway, or Front Door with Private Link) puts it on the
internet. The database is the module's Flexible Server in the owner's
`postgres` subnet, or your own PostgreSQL (`existing_database = true`).

What the network owner provides first is listed in the module README under
[Existing network](../../README.md#existing-network).

```sh
cp terraform.tfvars.example terraform.tfvars   # fill in the values
terraform init
terraform apply                                # phase 1: create_services = false
# existing_database = true only: set the URL before migrating
$(terraform output -json commands | jq -r .set_database_url)   # edit the <...> first
$(terraform output -json commands | jq -r .migrate_start)
# wait until `migrate_status` shows Succeeded, then create_services = true
terraform apply                                # phase 2: server + workers
terraform output internal_ingress              # hand to the load balancer / DNS owner
# upload the hostname's certificate (commands.certificate_upload),
# create the asuid TXT from dns_records, set certificate_id
terraform apply                                # phase 3: custom domain
```

See the [module README](../../README.md) for details.

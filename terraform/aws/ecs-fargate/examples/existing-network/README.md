# Existing-network example — Butterfly on ECS Fargate

Butterfly inside a VPC that someone else owns. The module reads the VPC and
its subnets and changes nothing in them: no VPC, subnet, route table, NAT or
internet gateway, or VPC endpoint. The ALB is internal, so users reach it
from inside the network, and the certificate is one you import into ACM.
RDS can use a customer-managed KMS key.

What the network owner provides first is listed in the module README under
[Existing network](../../README.md#existing-network).

```sh
cp terraform.tfvars.example terraform.tfvars   # fill in the values
terraform init

# 1. Everything except the services
terraform apply

# 2. Migrate the database (see the module README → "Operations → Migrate")
terraform output -json commands | jq -r .migrate | sh

# 3. Services
#    terraform.tfvars: create_services = true
terraform apply

# 4. Point the hostname at the internal ALB in your private DNS
terraform output dns_records
```

See the [module README](../../README.md) for details.

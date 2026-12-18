# Minimal example — Butterfly on ECS Fargate

Smallest working configuration: module defaults everywhere, an ACM
certificate requested by the module, services created in a second apply.

```sh
cp terraform.tfvars.example terraform.tfvars   # fill in region, hostname, image
terraform init

# 1. Certificate request only, then create the validation CNAME it prints
terraform apply -target=module.butterfly.aws_acm_certificate.this
terraform output dns_records

# 2. Everything except the services (waits until the certificate is ISSUED)
terraform apply

# 3. Migrate the database (see the module README → "Operations → Migrate")
terraform output -json commands | jq -r .migrate | sh

# 4. Services
#    terraform.tfvars: create_services = true
terraform apply
```

Then point `hostname` at the ALB (`terraform output dns_records`). See
[`../../README.md`](../../README.md) for the full flow.

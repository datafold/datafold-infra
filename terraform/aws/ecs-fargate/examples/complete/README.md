# Complete example — Butterfly on ECS Fargate

The knobs most deployments tune: tasks spread over three AZs
(`single_az = false`) with one NAT gateway each, a Multi-AZ
`db.m7g.large` with a connection budget for every task, a web tier of two
fixed tasks, the module's three worker classes written out to tune
(`scheduler`, `diffs` and `thunderbolt`, one task each), an ALB
restricted to known CIDRs with deletion protection, an **imported**
certificate (so the apply never waits for DNS validation), longer log
retention, the module's OpenTelemetry collector (metrics to Amazon Managed
Service for Prometheus), and tags. The admin panel (`sudo`) stays off. See the
module README → "Scaling" for how the classes are chosen and why every
queue needs a class on ECS.

```sh
cp terraform.tfvars.example terraform.tfvars   # fill in the placeholders
terraform init
terraform apply                                 # phase 1: no services yet
terraform output -json commands | jq -r .migrate | sh   # then wait for it, see the module README
# terraform.tfvars: create_services = true
terraform apply                                 # phase 2: server + workers
terraform output dns_records                    # create the alias record
```

See [`../../README.md`](../../README.md) for every input and the operations
guide.

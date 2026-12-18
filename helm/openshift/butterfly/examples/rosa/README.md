# ROSA example: a test deployment on Red Hat OpenShift Service on AWS

A Terraform configuration that tries the chart on a real OpenShift cluster:
an existing ROSA cluster, RDS for PostgreSQL in its VPC, and the chart under
conditions at least as strict as a locked-down cluster:

- Pod Security Admission `restricted`, enforced on the namespace; with
  `cells` (on by default) `privileged` is enforced
  and `restricted` only audited and warned, because the workers that build
  agent cells run with an unconfined seccomp profile (chart README → Cells).
- An SCC stricter than `restricted-v2` (no capability can be added), which
  every pod but the cell workers must run under (`hardened_scc`, on by
  default).
- The cell workers under `nested-container` (OpenShift 4.20 or newer), or
  with `cells_mode = "custom-scc"` under the chart's
  [`scc/butterfly-cells.yaml`](../../scc/butterfly-cells.yaml), which this
  configuration then creates (OpenShift 4.19 and older).
- A database login that is not a superuser (the RDS master), so the
  `createrole_self_grant` preparation is part of the run.
- The chart's NetworkPolicies, Route and dedicated ServiceAccounts.

It is for testing, not production: the database has no deletion protection
and no final snapshot, and the encryption key is not protected against
`terraform destroy`.

## Before you start

A run from cluster to teardown takes a few hours, longer than an AWS SSO
session or a `rosa login` may last. Check both before you tear down
(`aws sts get-caller-identity`, `rosa whoami`), and log in again if needed.

1. A ROSA cluster (ROSA with hosted control planes is the quickest) with at
   least two worker nodes of 4 vCPU and 16 GiB. The sizes in `main.tf` fit
   that; the chart's defaults need much more.

   ```sh
   rosa create network rosa-quickstart-default-vpc --param Name=<stack> \
     --param Region=<region> --param AvailabilityZoneCount=2  # a VPC (CloudFormation)
   rosa create account-roles --hosted-cp --mode auto
   rosa create oidc-config --mode auto
   rosa create cluster --hosted-cp --sts --mode auto --cluster-name <name> \
     --subnet-ids <private and public subnet ids> --compute-machine-type m5.xlarge --replicas 2
   rosa create admin --cluster <name>        # prints an `oc login` command
   ```

   Two availability zones, because an RDS subnet group needs subnets in two
   (`private_subnet_ids`); the cluster itself can use one of them.

2. `oc login` as a cluster administrator (the SCC is cluster-scoped). The
   providers use the kubeconfig that `oc login` writes.

3. The Butterfly image in a registry that the cluster can pull from, and its
   tag. For a registry that needs credentials, pass a `.dockerconfigjson`
   document in `TF_VAR_registry_auth`. An ECR token
   (`aws ecr get-login-password`) lasts 12 hours: pods keep the images
   they have pulled, but a new node or a new tag after that needs a new
   token and another `terraform apply`.

4. The values for `terraform.tfvars`:

   ```sh
   oc get ingresses.config cluster -o jsonpath='{.spec.domain}'               # hostname: butterfly.<this>
   oc get network.config cluster -o jsonpath='{.spec.clusterNetwork[*].cidr}' # cluster_network_cidr
   rosa describe cluster -c <name>                                            # subnets; the VPC is theirs
   ```

## Run

```sh
cp terraform.tfvars.example terraform.tfvars   # fill it in
terraform init
terraform apply
```

One apply makes the database, the namespace, the Secret and the SCC, runs the
database preparation Job, then installs the chart. The chart's migrate hook
runs before the server and the workers start; the apply waits for all of it
(up to 30 minutes).

Then:

```sh
terraform output -json commands | jq -r .pods    # every pod Running, SCC = <name>-hardened (cell workers: nested-container)
terraform output -raw install_password
open "$(terraform output -raw url)/setup"
```

## What to check

| Check | How |
|---|---|
| Every pod is admitted under the stricter SCC | `commands.pods`: the SCC column says `<name>-hardened`, and `nested-container` (or `butterfly-cells`) for the scheduler and thunderbolt workers with `cells` |
| The cell workers can build a cell | `oc -n <namespace> logs deploy/<name>-worker-scheduler -c worker \| grep 'cell support'` says `ok=True` |
| No pod runs as a fixed UID, except the cell workers | `oc get pods -o jsonpath='{..runAsUser}'`: numbers from the project's range, and 1000 (inside a user namespace) for the cell workers with `nested-container`; with `custom-scc` every pod is in the project's range |
| The migration ran as a non-superuser | `commands.migrate_log` ends at head, without `must be able to SET ROLE` |
| HTTPS only | `curl -sI http://<hostname>` answers with a redirect to https |
| The setup page and a first diff | `/setup`, then add the RDS database as a data source and run a diff |
| The workers write their scratch | A diff that spills; `oc exec deploy/butterfly-worker-diffs -- df -h /data` |
| An upgrade fits next to the running release | Change a value (for example `logLevel`) and apply again: the migrate hook schedules at once, and no pod stays Pending |
| NetworkPolicies | From another namespace, `curl http://butterfly-server.butterfly:5000/livez` times out |

## Tear down

```sh
terraform destroy
```

Then delete the cluster, and what it used if nothing else uses it:

```sh
rosa delete cluster -c <name> --watch
rosa delete operator-roles --prefix <prefix> --mode auto
rosa delete oidc-provider --oidc-config-id <id> --mode auto
rosa delete account-roles --prefix <prefix> --hosted-cp --mode auto
# The cluster's uninstall leaves a security group in the VPC that blocks
# deleting the network stack:
aws ec2 describe-security-groups \
  --filters Name=vpc-id,Values=<vpc id> Name=group-name,Values='*-vpce-private-router' \
  --query 'SecurityGroups[].GroupId' --output text |
  xargs -rn1 aws ec2 delete-security-group --group-id
aws cloudformation delete-stack --stack-name <stack>
```

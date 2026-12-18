# Complete example: Butterfly on Cloud Run

The knobs production deployments usually change:

- an **imported certificate** (uploaded with `gcloud compute
  ssl-certificates create`, referenced by name — the key never enters state);
- **high-availability Cloud SQL** (`REGIONAL`), a larger tier, more backups
  and `max_connections` raised for two server instances and three worker
  instances;
- **sizing** for the server (a fixed 2 instances, 4 vCPU / 16 GiB) and the
  module's three **worker classes** written out to tune, one floor worker
  each: `scheduler` (`io,orchestration,monitors,compute,highmem`, 2 vCPU /
  8 GiB), `diffs` (`storage,storagehigh,warehouse`, 8 vCPU / 32 GiB) and
  `thunderbolt` (`thunderbolt,ci`, 4 vCPU / 16 GiB) (module README →
  "Scaling");
- **labels** on every resource (module `labels` + provider `default_labels`);
- the Datafold support panel (`sudo`) explicitly off.

The deployment flow is the same as the [minimal example](../minimal/README.md):
apply with `create_services = false`, run the migrate job, apply with
`create_services = true`, create the DNS record. See the
[module README](../../README.md).

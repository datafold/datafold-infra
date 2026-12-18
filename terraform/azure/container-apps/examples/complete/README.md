# Complete example — Butterfly on Azure Container Apps

The knobs most deployments tune:

- an existing resource group and your own tags;
- General Purpose PostgreSQL with zone-redundant HA, more storage, longer backups;
- two fixed server instances;
- the module's three worker classes written out to tune: `scheduler`
  (`io,orchestration,monitors,compute,highmem`, one floor worker), `diffs`
  (`storage,storagehigh,warehouse`, one floor worker on a dedicated `D4`
  node, 4 vCPU / 16 GiB) and `thunderbolt` (`thunderbolt,ci`, no floor
  worker and a burst pool of up to two run-to-completion workers, which adds
  the pool controller);
- AcrPull granted by the module on your registry (`acr_id`);
- a certificate you obtained yourself, uploaded to the environment and bound by id;
- Key Vault purge protection, longer log retention;
- the admin panel left off (`sudo = null`).

The deployment flow is the same as the [minimal example](../minimal/README.md);
phase 3 sets `certificate_id` instead of a flag. Note that with
`purge_protection_enabled = true` a destroyed Key Vault stays soft-deleted for
the retention period and its name cannot be reused until then.

See the [module README](../../README.md) for details.

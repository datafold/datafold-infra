# Minimal example: the chart with the values every install needs

`values.yaml` sets the image, the Secret, the hostname and the trusted proxy
range; everything else keeps the chart's defaults.

```sh
oc new-project butterfly
oc create secret generic butterfly \
  --from-literal=DATAFOLD_DATABASE_URL='postgresql://butterfly:…@db.example.com:5432/butterfly?sslmode=require' \
  --from-literal=DATAFOLD_DB_ENCRYPTION_KEY="$(openssl rand -hex 32)" \
  --from-literal=DATAFOLD_INSTALL_PASSWORD="$(openssl rand -hex 16)"

# edit values.yaml: image, hostname, forwardedAllowIps
helm upgrade --install butterfly ../.. -n butterfly -f values.yaml --timeout 30m
```

Before the first install, prepare the database (the chart README →
Prerequisites). Then open `https://<hostname>/setup`.

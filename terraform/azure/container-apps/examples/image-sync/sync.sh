#!/usr/bin/env bash
# Butterfly image sync for Container Apps: what the job in main.tf runs on its
# schedule. One run (docs/image-sync.md in the repository has the reasoning):
#
#   newest  = the version label of SOURCE_IMAGE:FOLLOW_TAG, i.e. the build's own
#             tag <yyyymmdd-HHMMSS>-<sha10>; tags sort by time as strings
#   running = the version label of DEST_IMAGE:current
#   newest not newer than running       stop: up to date
#   copy newest under its own tag       only missing layers move; the digest is kept
#   no `current` yet                    point `current` at newest, stop (first delivery)
#   DEPLOY is not true                  stop: delivered only
#   no Butterfly deployment             stop
#   run <name>-migrate on newest        fails: stop; the next run tries again
#   point `current` and the registry's `butterfly-version` tag at newest, then
#   move every Butterfly job and app onto DEST_IMAGE:<newest>
#
# Container Apps may reuse a cached image for an unchanged tag, so Butterfly
# runs the build's own tag. Its Terraform reads that tag from the registry's
# `butterfly-version` resource tag and sees no change.
# Environment (main.tf): SOURCE_IMAGE FOLLOW_TAG SOURCE_KEY DEST_IMAGE DEPLOY
# BUTTERFLY_NAME CRANE_VERSION CRANE_SHA256 AZURE_CLIENT_ID SUBSCRIPTION_ID
# REGISTRY_ID BUTTERFLY_RESOURCE_GROUP.
set -euo pipefail
export LC_ALL=C

work=$(mktemp -d)
export DOCKER_CONFIG=$work

# crane (github.com/google/go-containerregistry) reads and copies images
# registry to registry, without a Docker daemon. Pinned by version and checksum.
curl -fsSL -o "$work/crane.tgz" \
  "https://github.com/google/go-containerregistry/releases/download/$CRANE_VERSION/go-containerregistry_Linux_x86_64.tar.gz"
echo "$CRANE_SHA256  $work/crane.tgz" | sha256sum -c --quiet -
python3 -W ignore -c 'import sys, tarfile; tarfile.open(sys.argv[1]).extract("crane", sys.argv[2])' "$work/crane.tgz" "$work"
crane() { "$work/crane" "$@"; }

# login <host> <user>, the password on stdin. Quiet unless it fails.
login() {
  local out
  out=$(crane auth login "$1" -u "$2" --password-stdin 2>&1) || { echo "$out" >&2 && return 1; }
}

# ---- Container Apps ----------------------------------------------------------

registry=${DEST_IMAGE%%/*}
rg=$BUTTERFLY_RESOURCE_GROUP
# The apps and jobs of the Butterfly deployment: named after BUTTERFLY_NAME, running DEST_IMAGE.
butterfly="[?starts_with(name, '$BUTTERFLY_NAME-') && starts_with(properties.template.containers[0].image, '$DEST_IMAGE:')].name"

dest_login() {
  az login --identity --client-id "$AZURE_CLIENT_ID" --output none
  az account set --subscription "$SUBSCRIPTION_ID"
  az acr login --name "${registry%%.*}" --expose-token --only-show-errors --query accessToken --output tsv |
    login "$registry" 00000000-0000-0000-0000-000000000000
}

promote() {
  crane tag "$DEST_IMAGE:$1" current
  az tag update --resource-id "$REGISTRY_ID" --operation Merge --tags "butterfly-version=$1" --output none
}

deployed() {
  az containerapp job show --name "$BUTTERFLY_NAME-migrate" --resource-group "$rg" --output none 2>/dev/null
}

# migrate <build>: run <name>-migrate on DEST_IMAGE:<build>. A start with
# `--image` replaces the whole container for that execution: it runs with no
# command, arguments or environment, does nothing and still succeeds. So the
# job's own template moves to the build and the job starts as it is, as on Cloud
# Run. The execution must carry that template (image, command, arguments and
# every environment name) before its success counts as a migration. On any
# failure from the template update on, including a failing `az` call (they run
# in conditions, so `set -e` does not exit early), the template goes back to the
# running build.
migrate() {
  local job=$BUTTERFLY_NAME-migrate container spec want got execution status
  container=$(az containerapp job show -n "$job" -g "$rg" --query 'properties.template.containers[0].name' -o tsv)
  spec="containers[?name=='$container'] | [0].{image: image, command: command, args: args, env: sort(env[].name || \`[]\`)}"
  status="not started (az failed)"
  if az containerapp job update -n "$job" -g "$rg" --container-name "$container" --image "$DEST_IMAGE:$1" --output none &&
    want=$(az containerapp job show -n "$job" -g "$rg" --query "properties.template.$spec" -o json) &&
    execution=$(az containerapp job start -n "$job" -g "$rg" --query name -o tsv); then
    echo "migrating: $execution"
    if ! got=$(az containerapp job execution show -n "$job" -g "$rg" --job-execution-name "$execution" \
      --query "properties.template.$spec" -o json) || [[ $got != "$want" ]]; then
      status="not run with the job's template (expected $want, ran ${got:-unknown})"
      az containerapp job stop -n "$job" -g "$rg" --job-execution-name "$execution" --output none || true
    else
      for _ in $(seq 120); do
        status=$(az containerapp job execution show -n "$job" -g "$rg" --job-execution-name "$execution" \
          --query properties.status -o tsv) || status=Unknown
        case $status in
          Succeeded) return 0 ;;
          Failed | Stopped | Degraded) break ;;
        esac
        sleep 15
      done
    fi
  fi
  az containerapp job update -n "$job" -g "$rg" --container-name "$container" --image "$DEST_IMAGE:$running" \
    --output none || true
  echo "migration of $1 is $status (az containerapp job logs show -n $job -g $rg --container $container);" \
    "the next run tries again" >&2
  exit 1
}

roll() {
  local names name failed=0
  names=$(az containerapp job list -g "$rg" --query "$butterfly" -o tsv)
  for name in $names; do
    echo "updating job $name"
    az containerapp job update -n "$name" -g "$rg" --image "$DEST_IMAGE:$1" --output none || failed=1
  done
  names=$(az containerapp list -g "$rg" --query "$butterfly" -o tsv)
  for name in $names; do
    echo "rolling $name"
    az containerapp update -n "$name" -g "$rg" --image "$DEST_IMAGE:$1" --output none || failed=1
  done
  if ((failed)); then
    echo "current is $1 and the schema has moved, so nothing rolls back: fix forward," \
      "then apply the Butterfly configuration, which moves what is left onto $1" >&2
  fi
  return $failed
}

# ---- every cloud -------------------------------------------------------------

if [[ $SOURCE_KEY == REPLACE_ME ]]; then
  echo "SOURCE_KEY is the placeholder: store Datafold's key first (README → commands.set_source_key)" >&2
  exit 1
fi
printf '%s' "$SOURCE_KEY" | login "${SOURCE_IMAGE%%/*}" _json_key
dest_login

# The build's own tag, from the version label CI stamps on every image.
version() {
  crane config --platform linux/amd64 "$1" | grep -o '"org.opencontainers.image.version":"[^"]*"' | cut -d'"' -f4
}
build='^[0-9]{8}-[0-9]{6}-[0-9a-f]+$'

newest=$(version "$SOURCE_IMAGE:$FOLLOW_TAG" || true)
if [[ ! $newest =~ $build ]]; then
  echo "$SOURCE_IMAGE:$FOLLOW_TAG carries no build version label ('$newest')" >&2
  exit 1
fi

if found=$(crane digest "$DEST_IMAGE:current" 2>&1); then
  running=$(version "$DEST_IMAGE:current" || true)
  if [[ ! $running =~ $build ]]; then
    echo "current is not a Datafold build ('$running'); leaving it alone"
    exit 0
  fi
elif [[ $found =~ MANIFEST_UNKNOWN|NAME_UNKNOWN|NOT_FOUND|404 ]]; then
  running=
else
  echo "$found" >&2
  exit 1
fi

if [[ -n $running && ! $newest > $running ]]; then
  echo "up to date: current is $running, $FOLLOW_TAG is $newest"
  exit 0
fi

digest=$(crane digest "$SOURCE_IMAGE:$newest")
if [[ $(crane digest "$DEST_IMAGE:$newest" 2>/dev/null || true) != "$digest" ]]; then
  echo "copying $newest ($digest)"
  crane copy "$SOURCE_IMAGE:$newest" "$DEST_IMAGE:$newest"
fi

if [[ -z $running ]]; then
  promote "$newest"
  echo "first delivery: current is $newest"
  exit 0
fi
if [[ $DEPLOY != true ]]; then
  echo "delivered $newest; deploys are off, current stays $running"
  exit 0
fi
if ! deployed; then
  echo "delivered $newest; no Butterfly deployment named $BUTTERFLY_NAME, current stays $running"
  exit 0
fi

echo "deploying $newest over $running"
migrate "$newest"
promote "$newest"
roll "$newest"
echo "deployed $newest"

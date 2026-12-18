#!/usr/bin/env bash
# Butterfly image sync for ECS: what the CodeBuild project in main.tf runs on
# its schedule. One run (docs/image-sync.md in the repository has the reasoning):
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
#   point `current` at newest, then force a new deployment of every service in
#   the cluster and wait for them
#
# Butterfly references DEST_IMAGE:current, so its Terraform sees no change.
# Environment (main.tf): SOURCE_IMAGE FOLLOW_TAG SOURCE_KEY DEST_IMAGE DEPLOY
# BUTTERFLY_NAME CRANE_VERSION CRANE_SHA256, and AWS_REGION from CodeBuild.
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

# ---- ECS ---------------------------------------------------------------------

# The module's cluster is named after BUTTERFLY_NAME and holds only its services.
cluster=$BUTTERFLY_NAME

dest_login() {
  aws ecr get-login-password | login "${DEST_IMAGE%%/*}" AWS
}

promote() { crane tag "$DEST_IMAGE:$1" current; }

# The server's network configuration, which migrate runs with too; null without a server.
deployed() {
  network=$(aws ecs describe-services --cluster "$cluster" --services "$cluster-server" \
    --query "services[?status=='ACTIVE'] | [0].networkConfiguration" --output json 2>/dev/null || echo null)
  [[ $network != null ]]
}

migrate() {
  local definition arn task status=PENDING code
  # run-task cannot override an image: register the migrate task definition
  # with this build for this one task. Terraform keeps tracking its own revision.
  definition=$(aws ecs describe-task-definition --task-definition "$cluster-migrate" --query taskDefinition --output json |
    jq --arg image "$DEST_IMAGE:$1" '.containerDefinitions[0].image = $image
      | {family, taskRoleArn, executionRoleArn, networkMode, containerDefinitions, volumes,
         requiresCompatibilities, cpu, memory, runtimePlatform, ephemeralStorage}
      | with_entries(select(.value != null))')
  arn=$(aws ecs register-task-definition --cli-input-json "$definition" --query taskDefinition.taskDefinitionArn --output text)
  task=$(aws ecs run-task --cluster "$cluster" --task-definition "$arn" --launch-type FARGATE --platform-version LATEST \
    --network-configuration "$network" --started-by image-sync --query 'tasks[0].taskArn' --output text)
  aws ecs deregister-task-definition --task-definition "$arn" --query taskDefinition.status --output text >/dev/null
  if [[ $task == None ]]; then
    echo "migration of $1 did not start; the next run tries again" >&2
    exit 1
  fi
  echo "migrating: $task"
  for _ in $(seq 120); do
    status=$(aws ecs describe-tasks --cluster "$cluster" --tasks "$task" --query 'tasks[0].lastStatus' --output text)
    [[ $status == STOPPED ]] && break
    sleep 15
  done
  code=$(aws ecs describe-tasks --cluster "$cluster" --tasks "$task" \
    --query 'tasks[0].[containers[0].exitCode, stoppedReason]' --output text)
  if [[ ${code%%[[:space:]]*} != 0 ]]; then
    echo "migration of $1 is $status (exit code, reason: $code); the next run tries again" >&2
    exit 1
  fi
}

roll() {
  local arns arn service deployment state failed=0
  local -A rolling=()
  arns=$(aws ecs list-services --cluster "$cluster" --query 'serviceArns[]' --output text)
  for arn in $arns; do
    service=${arn##*/}
    deployment=$(aws ecs update-service --cluster "$cluster" --service "$service" --force-new-deployment \
      --query "service.deployments[?status=='PRIMARY'] | [0].id" --output text)
    rolling[$service]=$deployment
    echo "rolling $service: $deployment"
  done
  # A deployment the circuit breaker rolled back is FAILED, or gone.
  for service in "${!rolling[@]}"; do
    for _ in $(seq 60); do
      state=$(aws ecs describe-services --cluster "$cluster" --services "$service" \
        --query "services[0].deployments[?id=='${rolling[$service]}'] | [0].rolloutState" --output text)
      [[ $state == IN_PROGRESS ]] || break
      sleep 15
    done
    if [[ $state != COMPLETED ]]; then
      echo "$service: deployment ${rolling[$service]} is $state" >&2
      failed=1
    fi
  done
  if ((failed)); then
    echo "current is $1 and the schema has moved, so nothing rolls back: fix forward," \
      "then redeploy the services (the module's commands.roll_server / roll_workers)" >&2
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

#!/usr/bin/env bash
# Butterfly image sync for Cloud Run: what the job in main.tf runs on its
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
#   point `current` at newest, then roll every Butterfly job, service and
#   worker pool onto it
#
# Butterfly references DEST_IMAGE:current, so its Terraform sees no change.
# Environment (main.tf): SOURCE_IMAGE FOLLOW_TAG SOURCE_KEY DEST_IMAGE DEPLOY
# BUTTERFLY_NAME CRANE_VERSION CRANE_SHA256 PROJECT REGION.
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

# ---- Cloud Run ---------------------------------------------------------------

api="https://run.googleapis.com/v2/projects/$PROJECT/locations/$REGION"
# The resources the Butterfly module names after BUTTERFLY_NAME.
butterfly="^$BUTTERFLY_NAME-(server|migrate|manage|worker-[a-z0-9-]+)\$"

dest_login() {
  gcloud auth print-access-token | login "${DEST_IMAGE%%/*}" oauth2accesstoken
}

promote() { crane tag "$DEST_IMAGE:$1" current; }

run_api() {
  curl -fsS -H "Authorization: Bearer $(gcloud auth print-access-token)" -H 'Content-Type: application/json' "$@"
}

# json <op> [args]: the JSON handling of the Cloud Run v2 API, on stdin.
#   names <regex> <image>    the resources of a list response that match <regex> and run <image>
#   image <image> <ref>      the resource with every container running <image> set to <ref>
#   name                     the operation's name
#   state                    running | done | the operation's error
json() {
  python3 -c '
import json, re, sys
op, args, doc = sys.argv[1], sys.argv[2:], json.load(sys.stdin)

def images(node, image, ref=None):
    """Every container image under node that is <image>; replaced by ref if given."""
    found = []
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "image" and isinstance(value, str) and re.match(re.escape(image) + "[:@]", value):
                found.append(value)
                if ref:
                    node[key] = ref
            else:
                found += images(value, image, ref)
    elif isinstance(node, list):
        for value in node:
            found += images(value, image, ref)
    return found

if op == "names":
    pattern, image = args
    for kind in ("jobs", "services", "workerPools"):
        for resource in doc.get(kind, []):
            name = resource["name"].rsplit("/", 1)[1]
            if re.match(pattern, name) and images(resource.get("template"), image):
                print(name)
elif op == "image":
    images(doc.get("template"), *args)
    json.dump(doc, sys.stdout)
elif op == "name":
    print(doc["name"])
elif op == "state":
    print(json.dumps(doc["error"]) if "error" in doc else "done" if doc.get("done") else "running")
' "$@"
}

# patch <collection/name> [query]: PATCH the resource on stdin, wait for it to settle.
patch() {
  local operation state
  operation=$(run_api -X PATCH "$api/$1${2:-}" --data-binary @- | json name)
  for _ in $(seq 180); do
    state=$(run_api "https://run.googleapis.com/v2/$operation" | json state)
    case $state in
      done) return 0 ;;
      running) sleep 10 ;;
      *) echo "$1: $state" >&2 && return 1 ;;
    esac
  done
  echo "$1: not done after 30 min" >&2
  return 1
}

# set_image <collection/name> <ref>: run <ref> wherever the resource runs DEST_IMAGE.
set_image() { run_api "$api/$1" | json image "$DEST_IMAGE" "$2" | patch "$1"; }

deployed() {
  [[ $(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(gcloud auth print-access-token)" \
    "$api/jobs/$BUTTERFLY_NAME-migrate") == 200 ]]
}

migrate() {
  local job=$BUTTERFLY_NAME-migrate
  set_image "jobs/$job" "$DEST_IMAGE:$1"
  if ! gcloud run jobs execute "$job" --project "$PROJECT" --region "$REGION" --wait; then
    set_image "jobs/$job" "$DEST_IMAGE:current"
    echo "migration of $1 failed (gcloud run jobs executions list --job $job); the next run tries again" >&2
    exit 1
  fi
}

roll() {
  local kind names name failed=0
  for kind in jobs services workerPools; do
    names=$(run_api "$api/$kind" | json names "$butterfly" "$DEST_IMAGE")
    for name in $names; do
      echo "rolling $kind/$name"
      if [[ $kind == jobs ]]; then
        # A job resolves its tag only when its spec changes: pin the build,
        # then go back to `current`, which now resolves to it.
        if ! { set_image "jobs/$name" "$DEST_IMAGE:$1" && set_image "jobs/$name" "$DEST_IMAGE:current"; }; then
          failed=1
        fi
      # A new revision of the unchanged spec resolves `current` again.
      elif ! run_api "$api/$kind/$name" | patch "$kind/$name" '?forceNewRevision=true'; then
        failed=1
      fi
    done
  done
  if ((failed)); then
    echo "current is $1 and the schema has moved, so nothing rolls back: fix forward," \
      "then redeploy what did not roll (the module's commands.roll_server / roll_workers)" >&2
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

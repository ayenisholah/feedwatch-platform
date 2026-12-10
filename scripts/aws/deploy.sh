#!/usr/bin/env bash
# Deploys or redeploys Feedwatch on the EC2 host. Run as root, by user data at first boot and by
# SSM Run Command afterwards (docs/DEPLOYMENT.md). Idempotent.
#
# BUILD=ecr (the target): images come from ECR and the site from S3, both published by CodeBuild.
# BUILD=host (the default until the CodeBuild quota is raised, ADR 0007): this arm64 host builds the
# images and the static site itself from the public repos at main.
#
# ROLLBACK_TAG (set by the SSM document Tag parameter): skip the build and start this image tag.
set -euo pipefail
export AWS_REGION=eu-north-1 AWS_DEFAULT_REGION=eu-north-1
APP=/opt/feedwatch
cd "$APP/platform"
git pull --ff-only --quiet

param() { aws ssm get-parameter --name "$1" ${2:+--with-decryption} --query Parameter.Value --output text; }

SITE_URL=$(param /feedwatch/site/url)
export SITE_URL

# Runtime configuration. Each service gets its own env file (mode 600) with only what it needs:
# the InfluxDB admin token and passwords reach InfluxDB and Grafana only, and the poller and API
# get bucket-scoped tokens (influx_tokens below). Nothing here is printed.
umask 077
ADMIN_TOKEN=$(param /feedwatch/influx/token secure)
# write_env FILE: writes stdin to $APP/FILE atomically.
write_env() { cat > "$APP/$1.tmp" && mv "$APP/$1.tmp" "$APP/$1"; }
write_env .env.influxdb <<ENV
DOCKER_INFLUXDB_INIT_MODE=setup
DOCKER_INFLUXDB_INIT_USERNAME=feedwatch
DOCKER_INFLUXDB_INIT_PASSWORD=$(param /feedwatch/influx/password secure)
DOCKER_INFLUXDB_INIT_ORG=feedwatch
DOCKER_INFLUXDB_INIT_BUCKET=feedwatch
DOCKER_INFLUXDB_INIT_RETENTION=30d
DOCKER_INFLUXDB_INIT_ADMIN_TOKEN=$ADMIN_TOKEN
ENV
# Compose reads every service's env_file on any command, so they must exist before the first one.
for f in .env.poller .env.api .env.grafana; do [ -f "$APP/$f" ] || : > "$APP/$f"; done
umask 022

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
export REGISTRY="$ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com"
export SITE_ADDRESS="$(param /feedwatch/site/address 2>/dev/null || echo :80)"

BUILD="${BUILD:-$(param /feedwatch/build/mode 2>/dev/null || echo host)}"
mkdir -p "$APP/site" "$APP/src"

checkout() {
  local repo=$1 dir="$APP/src/$1"
  if [ -d "$dir/.git" ]; then git -C "$dir" pull --ff-only --quiet; else git clone --quiet --depth 1 "https://github.com/ayenisholah/$repo" "$dir"; fi
}
short_sha() { git -C "$1" rev-parse --short=7 HEAD; }

# Release tag (ADR 0009). Rollback mode: ROLLBACK_TAG comes from the SSM document Tag parameter.
# Host builds: platform, poller and API commits joined, so a merge to any repo that feeds an image
# or the compose file gets a new tag. The platform commit alone would stay the same when only
# feedwatch-api or feedwatch-poller changes, and the rebuild would overwrite the previous release.
if [ -n "${ROLLBACK_TAG:-}" ]; then
  TAG="$ROLLBACK_TAG"
  ROLLBACK=1
elif [ "$BUILD" = "host" ]; then
  for repo in feedwatch-poller feedwatch-api feedwatch-web; do checkout "$repo"; done
  TAG="$(short_sha "$APP/platform")-$(short_sha "$APP/src/feedwatch-poller")-$(short_sha "$APP/src/feedwatch-api")"
  ROLLBACK=
else
  # TODO: BUILD=ecr: CodeBuild publishes :latest only, so there is no earlier tag to roll back to.
  TAG="${TAG:-latest}"
  ROLLBACK=
fi
export TAG

if [ -n "$ROLLBACK" ]; then
  # Refuse before touching anything if the release to roll back to is no longer on disk.
  for name in feedwatch-api feedwatch-poller; do
    if ! docker image inspect "$REGISTRY/$name:$TAG" >/dev/null 2>&1; then
      echo "rollback: image $name:$TAG is not on this host" >&2
      exit 1
    fi
  done
  # TODO: the static site is not versioned, so a rollback keeps the newest feedwatch-web build.
elif [ "$BUILD" = "host" ]; then
  # COMMIT_SHA goes into the API binary (/api/health "commit") and the image's revision label.
  docker build --quiet --build-arg "COMMIT_SHA=$(short_sha "$APP/src/feedwatch-api")" \
    -t "$REGISTRY/feedwatch-api:$TAG" "$APP/src/feedwatch-api" >/dev/null
  docker build --quiet -t "$REGISTRY/feedwatch-poller:$TAG" "$APP/src/feedwatch-poller" >/dev/null
  docker run --rm -v "$APP/src/feedwatch-web:/app" -w /app node:24-alpine \
    sh -c "npm ci --no-audit --no-fund --ignore-scripts >/dev/null && npx next build >/dev/null"
  # Replace the contents, not the directory: the router bind-mounts $APP/site, and a renamed
  # directory would leave it serving the deleted one.
  find "$APP/site" -mindepth 1 -delete
  cp -a "$APP/src/feedwatch-web/out/." "$APP/site/"
  docker compose -f compose.aws.yaml pull --quiet router influxdb grafana
else
  aws s3 sync "s3://$(param /feedwatch/site/bucket)" "$APP/site" --delete --only-show-errors
  aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
  docker compose -f compose.aws.yaml pull --quiet
fi

# InfluxDB first: the scoped tokens are created through it.
docker compose -f compose.aws.yaml up -d influxdb
for _ in $(seq 1 60); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' "$(docker compose -f compose.aws.yaml ps -q influxdb)")" = healthy ] && break
  sleep 2
done

# influx ARGS...: the influx CLI inside the InfluxDB container, as the admin. The token goes in
# through the environment, not the command line.
influx() { docker compose -f compose.aws.yaml exec -T -e INFLUX_TOKEN="$ADMIN_TOKEN" influxdb influx "$@"; }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }

# influx_tokens: sets READ_TOKEN (API, Grafana: read the bucket) and POLLER_TOKEN (read and write
# the bucket). They're created once and kept in $APP/influx-tokens.env (mode 600), and recreated if
# InfluxDB no longer has them, such as after a fresh data volume.
influx_tokens() {
  local file="$APP/influx-tokens.env" bucket
  if [ -f "$file" ]; then
    # shellcheck disable=SC1090
    . "$file"
    if influx auth list --json | READ_TOKEN="$READ_TOKEN" POLLER_TOKEN="$POLLER_TOKEN" python3 -c '
import json, os, sys
active = {a["token"] for a in json.load(sys.stdin) if a.get("status") == "active"}
sys.exit(0 if {os.environ["READ_TOKEN"], os.environ["POLLER_TOKEN"]} <= active else 1)'; then
      return
    fi
  fi
  # Remove earlier copies by description, so tokens don't pile up.
  influx auth list --json |
    json '"\n".join(a["id"] for a in d if a.get("description", "").startswith("feedwatch-scoped:"))' |
    while read -r id; do
      # An if, not &&: a false test as the loop's last command would fail the pipeline under set -e.
      # </dev/null: exec would otherwise read the rest of the IDs from this loop's input.
      if [ -n "$id" ]; then influx auth delete --id "$id" >/dev/null </dev/null; fi
    done
  bucket=$(influx bucket list --org feedwatch --name feedwatch --json | json 'd[0]["id"]')
  READ_TOKEN=$(influx auth create --org feedwatch --read-bucket "$bucket" \
    --description "feedwatch-scoped: read (api, grafana)" --json | json '(d[0] if isinstance(d, list) else d)["token"]')
  POLLER_TOKEN=$(influx auth create --org feedwatch --read-bucket "$bucket" --write-bucket "$bucket" \
    --description "feedwatch-scoped: read and write (poller)" --json | json '(d[0] if isinstance(d, list) else d)["token"]')
  (umask 077 && printf 'READ_TOKEN=%s\nPOLLER_TOKEN=%s\n' "$READ_TOKEN" "$POLLER_TOKEN" > "$file")
}
influx_tokens

umask 077
write_env .env.poller <<ENV
RUST_LOG=info
FEEDWATCH_RPC_ETHEREUM=$(param /feedwatch/rpc/ethereum)
FEEDWATCH_RPC_ARBITRUM=$(param /feedwatch/rpc/arbitrum)
FEEDWATCH_RPC_BASE=$(param /feedwatch/rpc/base)
FEEDWATCH_POLL_INTERVAL_SECS=15
INFLUX_URL=http://influxdb:8086
INFLUX_ORG=feedwatch
INFLUX_BUCKET=feedwatch
INFLUX_TOKEN=$POLLER_TOKEN
ENV
write_env .env.api <<ENV
RUST_LOG=info
INFLUX_URL=http://influxdb:8086
INFLUX_ORG=feedwatch
INFLUX_BUCKET=feedwatch
INFLUX_TOKEN=$READ_TOKEN
# The API allows CORS only from the site itself (GR-2).
FEEDWATCH_ALLOWED_ORIGIN=$SITE_URL
ENV
write_env .env.grafana <<ENV
GF_SECURITY_ADMIN_PASSWORD=$(param /feedwatch/grafana/admin-password secure)
INFLUX_TOKEN=$READ_TOKEN
ENV
umask 022
# The old shared file held every secret; nothing reads it any more.
rm -f "$APP/.env"

# The Deploy workflow reads these lines from the SSM command output (ADR 0009):
#   PREVIOUS_TAG  the release to roll back to
#   API_COMMIT    the commit /api/health must report, read from the API image's revision label
#   SWITCHING_TO  printed just before containers change: from here on a failure can leave the site
#                 broken, so the workflow smoke checks (and rolls back) even if this script fails.
# SSM keeps only the first 2500 characters of output, so keep stdout above this point quiet.
# tag.previous changes only when the release changes: redeploying the same tag keeps the
# rollback target instead of pointing it at the release that is running.
current=$(cat "$APP/tag.current" 2>/dev/null || echo none)
if [ -z "$ROLLBACK" ] && [ "$current" != "$TAG" ]; then echo "$current" > "$APP/tag.previous"; fi
echo "PREVIOUS_TAG=$(cat "$APP/tag.previous" 2>/dev/null || echo none)"
api_commit=$(docker image inspect -f '{{ index .Config.Labels "org.opencontainers.image.revision" }}' \
  "$REGISTRY/feedwatch-api:$TAG" 2>/dev/null || true)
case "$api_commit" in "" | "<no value>") api_commit=unknown ;; esac
echo "API_COMMIT=$api_commit"
echo "$TAG" > "$APP/tag.current"
echo "SWITCHING_TO=$TAG"

docker compose -f compose.aws.yaml up -d --remove-orphans
# The Caddyfile is a bind mount, so apply any change to it without restarting the router.
docker compose -f compose.aws.yaml exec -T router caddy reload --config /etc/caddy/Caddyfile >/dev/null

# Keep the running release (tag.current) and the rollback target (tag.previous) per service;
# remove every other commit-tagged image. Choose by release, not image age: a cached build (an
# unchanged poller) gives every release the same image and CreatedAt, so an age sort fell back
# to tag order and could delete the rollback target. Removing a tag from a shared image only
# untags it. Skipped in rollback mode: we just activated the previous image, don't remove it.
prune_old_images() {
  local name=$1 current previous
  current=$(cat "$APP/tag.current" 2>/dev/null || echo none)
  previous=$(cat "$APP/tag.previous" 2>/dev/null || echo none)
  docker images --filter "reference=$REGISTRY/$name" --format '{{.Tag}}' \
    | grep -vxF -e latest -e "$current" -e "$previous" \
    | xargs -r -I{} docker rmi "$REGISTRY/$name:{}" >/dev/null 2>&1 || true
}
if [ -z "$ROLLBACK" ]; then
  prune_old_images feedwatch-api
  prune_old_images feedwatch-poller
fi
docker image prune -f >/dev/null
# Host builds leave Docker build cache behind; unpruned it filled the 20 GB disk to 99% by
# 2026-11-18. Keep 3 GB, enough for fast incremental builds.
docker builder prune -f --keep-storage 3gb >/dev/null

# Record deployment or rollback event in InfluxDB for Grafana (best-effort).
event_type=$( [ -n "$ROLLBACK" ] && echo rollback || echo deploy )
influx write --org feedwatch --bucket feedwatch --precision s \
  "deployment,event=$event_type tag=\"$TAG\"" 2>/dev/null || true

docker compose -f compose.aws.yaml ps --format '{{.Service}} {{.State}}'

# Fail the deploy, so the Actions run shows it, while there's still room to act.
used=$(df --output=pcent / | tail -1 | tr -dc '0-9')
echo "disk ${used}% used"
if [ "$used" -gt 85 ]; then
  echo "disk is ${used}% full (over 85%): free space on the host" >&2
  exit 1
fi

#!/usr/bin/env bash
# Run on the deployment host, or send this file over SSH to `bash -se`.
set -Eeuo pipefail

source_root="${SECOND_ROOT:-/data/git/second}"
compose_root="${COMPOSE_ROOT:-/data/git/docker-compose}"
wait_timeout="${DEPLOY_WAIT_TIMEOUT:-300}"
init_overlay_dir="${BATCH_INIT_OVERLAY_DIR:-$HOME/.config/docker-compose/service-batch-init}"
search_overlay_dir="${NEWS_SEARCH_OVERLAY_DIR:-$source_root/news-search/deploy}"
first=service-batch-10180
second=service-batch-10181
first_file="$compose_root/second/docker-compose-service-batch-10180.yml"
second_file="$compose_root/second/docker-compose-service-batch-10181.yml"
rollout=(python3 "$compose_root/second/roll-service-batch-worker.py")
repos=(common-core common-database common-log service-batch)
stage=preflight

trap 'rc=$?; printf "Deployment failed: stage=%s, exit=%s. Further replacement stopped.\n" "$stage" "$rc" >&2; exit "$rc"' ERR

if [[ ! "$wait_timeout" =~ ^[1-9][0-9]*$ ]]; then
    printf 'DEPLOY_WAIT_TIMEOUT must be a positive number of seconds.\n' >&2
    exit 1
fi

# Share the deployment host lock used by Jenkins for the second projects.
lock_dir="$HOME/.local/state/jenkins-deploy"
mkdir -p "$lock_dir"
exec 9>"$lock_dir/second.lock"
flock -n 9

require_healthy() {
    local health
    health=$(docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$1")
    if [[ "$health" != 'running healthy' ]]; then
        printf '%s is not running and healthy; stopping deployment.\n' "$1" >&2
        return 1
    fi
}

require_image() {
    local actual
    actual=$(docker inspect --format '{{.Image}}' "$1")
    if [[ "$actual" != "$expected_image" ]]; then
        printf '%s is not using the image built by this deployment.\n' "$1" >&2
        return 1
    fi
}

worker_flag() {
    docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$1" \
        | awk -F= -v key="$2" 'BEGIN { flag="false" } $1==key { flag=$2 } END { print flag }'
}

preserve_worker_flag() {
    local key=$1 current
    if [[ -z "${!key+x}" ]]; then
        current=$(worker_flag "$first" "$key")
        if [[ "$current" != "$(worker_flag "$second" "$key")" ]]; then
            printf 'Workers disagree on %s. Set it explicitly for this deployment.\n' "$key" >&2
            exit 1
        fi
        printf -v "$key" '%s' "$current"
    fi
    if [[ "${!key}" != true && "${!key}" != false ]]; then
        printf '%s must be true or false.\n' "$key" >&2
        exit 1
    fi
    export "$key"
}

configured_worker_image() {
    local worker=$1
    shift
    docker compose "$@" config --format json | python3 -c '
import json
import sys

worker = sys.argv[1]
service = json.load(sys.stdin)["services"][worker]
if service.get("init") is not True:
    sys.exit(f"Effective Compose config for {worker} must use init: true.")
print(service["image"])
' "$worker"
}

preserve_worker_flag NEWS_SEARCH_ENABLED
preserve_worker_flag BATCH_DURABLE_DISPATCH_ENABLED
preserve_worker_flag MATTERMOST_AUTOMATIC_CHANNEL_RESET_ENABLED

first_compose=(-f "$first_file")
second_compose=(-f "$second_file")
for worker in "$first" "$second"; do
    overlays=()
    init_overlay="$init_overlay_dir/$worker.yml"
    search_overlay="$search_overlay_dir/compose.worker-${worker##*-}.yml"
    if [[ -f "$init_overlay" ]]; then
        overlays+=(-f "$init_overlay")
    fi
    if [[ -f "$search_overlay" ]]; then
        overlays+=(-f "$search_overlay")
    elif [[ "$NEWS_SEARCH_ENABLED" == true ]]; then
        printf 'Missing the news search overlay for %s: %s\n' "$worker" "$search_overlay" >&2
        exit 1
    fi
    if [[ "$worker" == "$first" ]]; then
        first_compose+=("${overlays[@]}")
    else
        second_compose+=("${overlays[@]}")
    fi
done

# Validate the merged Compose inputs before updating source or replacing containers.
image=$(configured_worker_image "$first" "${first_compose[@]}")
second_image=$(configured_worker_image "$second" "${second_compose[@]}")
if [[ "$image" != 'kimd0/service-batch:latest' || "$second_image" != "$image" ]]; then
    printf 'The two compose files must use kimd0/service-batch:latest.\n' >&2
    exit 1
fi
require_healthy "$second"
"${rollout[@]}" check "$first" "$second"
if [[ "$NEWS_SEARCH_ENABLED" == true ]]; then
    search_url="${NEWS_SEARCH_URL:-http://news-search:18081}"
    readiness=$(docker exec "$second" curl -fsS --max-time 5 "${search_url%/}/actuator/health/readiness")
    if ! grep -Eq '"keywordScanComplete"[[:space:]]*:[[:space:]]*true' <<< "$readiness"; then
        printf 'The initial news keyword scan must finish before enabling the workers.\n' >&2
        exit 1
    fi
fi

# The Dockerfile compiles these independent repositories together.
for repo in "${repos[@]}"; do
    directory="$source_root/$repo"
    branch=$(git -C "$directory" symbolic-ref --short HEAD)
    worktree_state=$(git -C "$directory" status --porcelain)
    if [[ "$branch" != master || -n "$worktree_state" ]]; then
        printf '%s must be on master with a clean working tree.\n' "$directory" >&2
        exit 1
    fi
done
stage=fetch
for repo in "${repos[@]}"; do
    git -C "$source_root/$repo" fetch --prune origin
    git -C "$source_root/$repo" merge-base --is-ancestor HEAD origin/master
done
stage=fast-forward
for repo in "${repos[@]}"; do
    git -C "$source_root/$repo" merge --ff-only origin/master
    printf '%s: %s\n' "$repo" "$(git -C "$source_root/$repo" rev-parse --short HEAD)"
done

# Build once while both old containers continue running.
stage=build
docker compose "${first_compose[@]}" build "$first"
expected_image=$(docker image inspect --format '{{.Id}}' "$image")

# Wait for the gateway to see each drain and replacement before proceeding.
stage=replace-10180
require_healthy "$second"
"${rollout[@]}" replace "$first" "$second" -- docker compose "${first_compose[@]}" up -d --no-deps --no-build --pull never \
    --force-recreate --wait --wait-timeout "$wait_timeout" "$first"
require_healthy "$first"
require_image "$first"

stage=replace-10181
"${rollout[@]}" replace "$second" "$first" -- docker compose "${second_compose[@]}" up -d --no-deps --no-build --pull never \
    --force-recreate --wait --wait-timeout "$wait_timeout" "$second"
require_healthy "$first"
require_healthy "$second"
require_image "$first"
require_image "$second"

printf 'Deployment complete: both instances are healthy, image=%s\n' "$expected_image"

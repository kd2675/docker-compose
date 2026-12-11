#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 4 && $# != 5 ]]; then
    echo "Usage: $0 <server-batch-checkout> <checkout-sha> <requested-sha> <verify-only> [preflight|execute]" >&2
    exit 2
fi

checkout_dir="$1"
checkout_sha="$2"
requested_sha="$3"
verify_only="$4"
action="${5:-execute}"

case "$verify_only" in
    true|false) ;;
    *) echo "VERIFY_ONLY must be true or false" >&2; exit 2 ;;
esac

case "$action" in
    preflight|execute) ;;
    *) echo "Action must be preflight or execute" >&2; exit 2 ;;
esac

if [[ ! "$checkout_sha" =~ ^[0-9a-f]{40}$ ]] ||
   [[ "$(git -C "$checkout_dir" rev-parse --verify HEAD)" != "$checkout_sha" ]]; then
    echo "The server-batch checkout does not match the Jenkins SCM revision" >&2
    exit 2
fi

if [[ -n "$requested_sha" ]]; then
    if [[ ! "$requested_sha" =~ ^[0-9a-fA-F]{40}$ ]]; then
        echo "GIT_REVISION must be a full Git commit SHA" >&2
        exit 2
    fi
    requested_sha="$(printf '%s' "$requested_sha" | tr '[:upper:]' '[:lower:]')"
    if [[ "$(git -C "$checkout_dir" cat-file -t "$requested_sha" 2>/dev/null)" != commit ]] ||
       ! git -C "$checkout_dir" merge-base --is-ancestor "$requested_sha" "$checkout_sha"; then
        echo "GIT_REVISION is not a commit on the configured Jenkins branch" >&2
        exit 2
    fi
fi

if [[ "$action" == preflight ]]; then
    printf 'Validated server-batch revision %s\n' "${requested_sha:-$checkout_sha}"
    exit 0
fi

printf 'Server-batch target %s (verify only: %s)\n' "${requested_sha:-$checkout_sha}" "$verify_only"
printf -v remote_command 'bash -s -- %q %q %q' "$verify_only" "$checkout_sha" "$requested_sha"
ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10 \
    -p 122 kimd0@kimd0.iptime.org "$remote_command" <<'REMOTE'
set -euo pipefail
verify="$1"
revision="$2"
requested_revision="$3"

require_checkout() {
    local path="$1" branch="$2" actual
    actual="$(git -C "$path" branch --show-current)"
    if [[ "$actual" != "$branch" && "$actual" != "jenkins-rollback/$branch" ]]; then
        echo "Unexpected checked out branch in $path; expected $branch or jenkins-rollback/$branch" >&2
        exit 1
    fi
    if [[ -n "$(git -C "$path" status --porcelain --untracked-files=no)" ]]; then
        echo "Tracked changes in $path; refusing to update" >&2
        exit 1
    fi
}

sync_checkout() {
    local path="$1" branch="$2" expected="${3:-}" requested="${4:-}" upstream
    require_checkout "$path" "$branch"
    git -C "$path" fetch origin "refs/heads/$branch:refs/remotes/origin/$branch"
    upstream="$(git -C "$path" rev-parse "refs/remotes/origin/$branch")"

    if [[ -n "$requested" ]]; then
        if [[ ! "$requested" =~ ^[0-9a-f]{40}$ ]] ||
           [[ "$(git -C "$path" cat-file -t "$requested" 2>/dev/null)" != commit ]] ||
           ! git -C "$path" merge-base --is-ancestor "$requested" "$upstream"; then
            echo "Requested revision does not belong to origin/$branch" >&2
            exit 2
        fi
        git -C "$path" checkout --no-overwrite-ignore -B "jenkins-rollback/$branch" "$requested"
        test "$(git -C "$path" rev-parse HEAD)" = "$requested"
        printf 'Selected revision %s in %s\n' "$requested" "$path"
        return
    fi

    if [[ -n "$expected" && "$expected" != "$upstream" ]]; then
        if git -C "$path" merge-base --is-ancestor "$expected" "$upstream"; then
            echo "Skipping stale Jenkins revision $expected; origin/$branch is now $upstream"
            exit 0
        fi
        echo "Jenkins revision no longer belongs to origin/$branch" >&2
        exit 1
    fi
    if ! git -C "$path" merge-base --is-ancestor "refs/heads/$branch" "$upstream"; then
        echo "Checkout $path cannot fast-forward $branch to origin/$branch" >&2
        exit 1
    fi
    if [[ "$(git -C "$path" branch --show-current)" != "$branch" ]]; then
        git -C "$path" checkout --no-overwrite-ignore "$branch"
    fi
    git -C "$path" merge --ff-only "$upstream"
    test "$(git -C "$path" rev-parse HEAD)" = "$upstream"
}

require_healthy() {
    local container="$1"
    test "$(docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$container")" = "running healthy"
}

app="/data/git/second/server-batch"
primary=server-batch-10290
cd /data/git/docker-compose
compose=(docker compose -f "$app/deploy/compose.prod.yaml")

if [[ "$verify" == true ]]; then
    require_checkout "$app" master
    git -C "$app" ls-remote --exit-code origin refs/heads/master >/dev/null
    "${compose[@]}" config --quiet
    require_healthy "$primary"
    echo "Verified server-batch: checkout, Compose, and health"
    exit 0
fi

# Serialize deploys with jobs that update shared build checkouts.
mkdir -p "$HOME/.local/state/jenkins-deploy"
exec 9>"$HOME/.local/state/jenkins-deploy/second.lock"
flock -w 900 9

sync_checkout "$app" master "$revision" "$requested_revision"
for repo in common-core common-database common-log; do
    sync_checkout "/data/git/second/$repo" master
done

"${compose[@]}" config --quiet
# Build the new image while the current container keeps serving traffic.
"${compose[@]}" build "$primary"
"${compose[@]}" up -d --no-deps --no-build --pull never --force-recreate --wait --wait-timeout 300 "$primary"
require_healthy "$primary"
echo "Deployed server-batch at ${requested_revision:-$revision} and verified health"
REMOTE

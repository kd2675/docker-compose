#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 4 || ( "$1" != resolve && "$1" != verify ) ]]; then
    echo "Usage: $0 {resolve|verify} <server-bus-checkout> <checkout-sha> <requested-sha>" >&2
    exit 2
fi

mode="$1"
checkout_dir="$2"
checkout_sha="$3"
requested_sha="$4"

if [[ ! "$checkout_sha" =~ ^[0-9a-f]{40}$ ]] ||
   [[ "$(git -C "$checkout_dir" rev-parse --verify HEAD)" != "$checkout_sha" ]]; then
    echo "The server-bus checkout does not match the Jenkins SCM revision" >&2
    exit 2
fi

selected_sha="$checkout_sha"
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
    selected_sha="$requested_sha"
fi

if [[ "$mode" == resolve ]]; then
    printf '%s\n' "$selected_sha"
    exit 0
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/kimd0-server-bus-ci.XXXXXXXX")"
trap 'find "$work" -depth -delete' EXIT
sources="$work/src"
mkdir -p "$sources"

export_repo() {
    local repository="$1" branch="$2" destination="$3" revision
    git clone --quiet --depth 1 --branch "$branch" "https://github.com/kd2675/$repository.git" "$work/$repository"
    revision="$(git -C "$work/$repository" rev-parse HEAD)"
    mkdir -p "$destination"
    git -C "$work/$repository" archive "$revision" | tar -xf - -C "$destination"
    printf 'Build input %s %s\n' "$repository" "$revision"
}

export_repo second master "$sources"
export_repo common-core master "$sources/common-core"
export_repo common-logstash main "$sources/common-logstash"
mkdir -p "$sources/server-bus"
git -C "$checkout_dir" archive "$selected_sha" | tar -xf - -C "$sources/server-bus"
printf 'Build input server-bus %s\n' "$selected_sha"

remote_script="$(cat <<'REMOTE'
set -euo pipefail
work="$(mktemp -d "${TMPDIR:-/tmp}/kimd0-server-bus-build.XXXXXXXX")"
trap 'find "$work" -depth -delete' EXIT
tar -xf - -C "$work"
docker buildx build --progress=plain --output=type=cacheonly -f "$work/server-bus/Dockerfile" "$work"
cd /data/git/docker-compose
docker compose -f /data/git/second/server-bus/deploy/compose.prod.yaml config --quiet
REMOTE
)"
printf -v remote_command 'bash -c %q' "$remote_script"
# Keep macOS AppleDouble files out of the Linux build context.
COPYFILE_DISABLE=1 tar -cf - -C "$sources" . |
    ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10 \
        -p 122 kimd0@kimd0.iptime.org "$remote_command"
printf 'Verified server-bus image at %s\n' "$selected_sha"

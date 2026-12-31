#!/usr/bin/env bash
# Preseed the source tree consumed by setup-idroid-macos.sh. That upstream
# script otherwise clones a moving default branch even when its action is pinned.
set -euo pipefail
work_dir="${1:?usage: prepare_idroid_source.sh WORK_DIR REVISION [REPOSITORY]}"
revision="${2:?a full iDroid commit is required}"
repository="${3:-https://github.com/tiann/iDroid.git}"
if [[ ! "$revision" =~ ^[0-9a-f]{40}$ ]]; then
  echo 'Expected a full lowercase iDroid commit SHA' >&2
  exit 2
fi
source_dir="$work_dir/iDroid"
# Never reuse a stale checkout or let upstream silently fall back to HEAD.
mkdir -p "$work_dir"
mkdir "$source_dir"
git -C "$source_dir" init --quiet
git -C "$source_dir" remote add origin "$repository"
git -C "$source_dir" fetch --depth 1 origin "$revision"
git -C "$source_dir" checkout --quiet --detach FETCH_HEAD
actual="$(git -C "$source_dir" rev-parse HEAD)"
test "$actual" = "$revision"
printf 'Pinned iDroid source: %s\n' "$actual"
